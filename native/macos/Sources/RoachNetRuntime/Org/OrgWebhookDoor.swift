import Foundation

final class OrgWebhookDoor {
    static let defaultPort = 38117
    static let bodyLimit = 1 << 20
    static let callsPerTriggerPerMinute = 30
    static let callsPerMinute = 120
    static let maxConnections = 16
    static let requestDeadline: TimeInterval = 20
    static let recentLimit = 25

    struct Settings: Equatable {
        var enabled = false
        var port = OrgWebhookDoor.defaultPort
    }

    weak var service: OrgService?
    private let path: String
    private let lock = NSLock()
    private var settings: Settings
    private var server: LoopbackHTTPServer?
    private var openError: String?
    private var calls: [Date] = []
    private var triggerCalls: [String: [Date]] = [:]
    private var recent: [JSON] = []

    init(root: String) {
        path = Path.join(root, "webhook-door.json")
        var loaded = Settings()
        if let text = Files.readText(path), let json = try? JSON.parse(text) {
            loaded.enabled = json["enabled"].boolValue ?? false
            if let port = json["port"].numberValue.flatMap(Self.validPort) { loaded.port = port }
        }
        settings = loaded
    }

    static func validPort(_ value: Double) -> Int? {
        guard value.isFinite, value == value.rounded(), value == 0 || (value >= 1_024 && value <= 65_535) else {
            return nil
        }
        return Int(value)
    }

    static func address(_ raw: String) -> String? {
        guard (1...128).contains(raw.count),
            raw.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
        else { return nil }
        return raw
    }

    func openIfEnabled() {
        lock.lock()
        defer { lock.unlock() }
        guard settings.enabled, server == nil else { return }
        open()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        shut()
    }

    func configure(_ body: OrgBody) throws -> JSON {
        lock.lock()
        defer { lock.unlock() }
        var next = settings
        if body.has("enabled") {
            guard let enabled = body.bool("enabled") else { throw requestError("enabled is true or false.") }
            next.enabled = enabled
        }
        if body.has("port") {
            guard let port = body.raw["port"].numberValue.flatMap(Self.validPort) else {
                throw requestError("The port is 0 (any free port) or a number from 1024 to 65535.")
            }
            next.port = port
        }
        let previous = settings
        let previousError = openError
        let wasOpen = server != nil
        if !next.enabled {
            shut()
            openError = nil
        } else if !wasOpen || next.port != previous.port {
            shut()
            settings = next
            guard open() else {
                let message = openError ?? "The webhook door couldn't open."
                settings = previous
                openError = previousError
                if wasOpen { open() }
                throw requestError(message, 409)
            }
        }
        guard next != previous else { return statusLocked() }
        settings = next
        do {
            try save()
        } catch {
            settings = previous
            shut()
            if wasOpen { open() }
            openError = previousError
            throw requestError("The webhook door's setting couldn't be saved.", 500)
        }
        return statusLocked()
    }

    func status() -> JSON {
        lock.lock()
        defer { lock.unlock() }
        return statusLocked()
    }

    private func statusLocked() -> JSON {
        let bound = server.map { Int($0.port) }
        return [
            "enabled": JSON(settings.enabled),
            "port": JSON(settings.port),
            "open": JSON(bound != nil),
            "boundPort": JSON(bound),
            "address": JSON(bound.map { "http://127.0.0.1:\($0)" }),
            "path": "/hooks/",
            "error": JSON(openError),
            "limits": [
                "bodyBytes": JSON(Self.bodyLimit),
                "callsPerTriggerPerMinute": JSON(Self.callsPerTriggerPerMinute),
                "callsPerMinute": JSON(Self.callsPerMinute),
            ],
            "recent": .array(recent),
        ]
    }

    @discardableResult
    private func open() -> Bool {
        let door = LoopbackHTTPServer(
            host: "127.0.0.1", port: UInt16(settings.port), maxBodyBytes: Self.bodyLimit,
            maxConnections: Self.maxConnections, requestDeadline: Self.requestDeadline
        ) { [weak self] request in
            self?.handle(&request) ?? .json(404, ["error": "Not found."])
        }
        do {
            try door.start()
            server = door
            openError = nil
            RuntimeLog.write("webhook door open on 127.0.0.1:\(door.port)")
            return true
        } catch {
            openError =
                settings.port == 0
                ? "The webhook door couldn't open a port."
                : "Port \(settings.port) is in use or can't be opened. Pick another port."
            RuntimeLog.write("webhook door couldn't open: \(error)")
            return false
        }
    }

    private func shut() {
        guard let server else { return }
        server.stop()
        self.server = nil
        RuntimeLog.write("webhook door shut")
    }

    private func save() throws {
        let document: JSON = [
            "enabled": JSON(settings.enabled), "port": JSON(settings.port), "updatedAt": JSON(JS.isoNow()),
        ]
        try Files.writePrettyJSON(document, to: path, mode: Files.privateFileMode)
    }

    func handle(_ request: inout HTTPRequest) -> HTTPResponse {
        let pathname = NativeRuntime.routedURL(request.target)?.pathname ?? ""
        let parts = pathname.split(separator: "/", omittingEmptySubsequences: false)
        guard request.method == "POST", parts.count == 3, parts[0].isEmpty, parts[1] == "hooks",
            let address = Self.address(String(parts[2]))
        else {
            return .json(404, ["error": "Not found."])
        }
        if let origin = request.header("origin"), !origin.trimmingCharacters(in: .whitespaces).isEmpty {
            return finish(403, "Calls from web pages aren't taken.", outcome: "web_page", target: nil, counted: false)
        }
        let now = Date()
        lock.lock()
        calls.removeAll { now.timeIntervalSince($0) >= 60 }
        let overAll = calls.count >= Self.callsPerMinute
        if !overAll { calls.append(now) }
        lock.unlock()
        if overAll {
            return finish(
                429, "Too many calls. Try again in a minute.", outcome: "limited", target: nil, counted: false)
        }

        guard let service, let target = service.webhookTarget(address) else {
            return finish(404, "Not found.", outcome: "unknown", target: nil, counted: true)
        }
        lock.lock()
        triggerCalls = triggerCalls.compactMapValues { times in
            let kept = times.filter { now.timeIntervalSince($0) < 60 }
            return kept.isEmpty ? nil : kept
        }
        let overTrigger = (triggerCalls[target.trigger.id]?.count ?? 0) >= Self.callsPerTriggerPerMinute
        if !overTrigger { triggerCalls[target.trigger.id, default: []].append(now) }
        lock.unlock()
        if overTrigger {
            return finish(
                429, "Too many calls. Try again in a minute.", outcome: "limited", target: target, counted: true)
        }
        guard OrgWebhookDoor.signed(target.trigger) else {
            return finish(403, Self.unsignedRefusal, outcome: "unsigned", target: target, counted: true)
        }

        let body: Data
        do {
            body = try request.body()
        } catch is BodyTooLarge {
            return finish(
                413, "Calls are at most \(Self.bodyLimit) bytes.", outcome: "too_large", target: target, counted: true)
        } catch {
            return finish(400, "Bad request.", outcome: "bad_request", target: target, counted: true)
        }
        if let declared = request.header("content-length").flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }),
            body.count != declared
        {
            return finish(
                400, "The call ended before its body did.", outcome: "bad_request", target: target, counted: true)
        }
        do {
            _ = try service.handleRoutineWebhook(address, headers: request.headers, rawBody: body, door: true)
            return finish(202, nil, outcome: "accepted", target: target, counted: true)
        } catch let error as RuntimeError where (400..<500).contains(error.statusCode) {
            let outcome = error.statusCode == 401 ? "refused" : error.statusCode == 403 ? "unsigned" : "not_accepted"
            return finish(error.statusCode, error.message, outcome: outcome, target: target, counted: true)
        } catch {
            return finish(500, "Not accepted.", outcome: "failed", target: target, counted: true)
        }
    }

    static let unsignedRefusal = "Only signed webhook triggers can be called through the webhook door."

    static func signed(_ trigger: OrgRoutineTrigger) -> Bool {
        trigger.signingMode == "bearer" || trigger.signingMode == "hmac_sha256"
    }

    private func finish(
        _ status: Int, _ message: String?, outcome: String, target: OrgService.WebhookTarget?, counted: Bool
    ) -> HTTPResponse {
        let entry: JSON = [
            "at": JSON(JS.isoNow()), "status": JSON(status), "outcome": JSON(outcome),
            "routineId": JSON(target?.routineId),
        ]
        lock.lock()
        recent.insert(entry, at: 0)
        if recent.count > Self.recentLimit { recent.removeLast(recent.count - Self.recentLimit) }
        lock.unlock()
        if counted {
            RuntimeLog.write("webhook door: \(status) \(outcome)\(target.map { " routine=\($0.routineId)" } ?? "")")
            if let tracer = service?.runtime.tracer,
                let trace = tracer.startTrace(
                    kind: "webhook", name: "Webhook door: \(outcome)", companyId: target?.companyId,
                    tags: ["webhook-door"],
                    metadata: JSONObject([("status", JSON(status)), ("routineId", JSON(target?.routineId))]))
            {
                trace.end(status: status < 300 ? "ok" : "error")
            }
        }
        guard status != 202 else { return .json(202, ["accepted": true]) }
        var response = HTTPResponse.json(status, ["error": JSON(message ?? "Not accepted.")])
        if status == 429 { response.headers.append(("retry-after", "60")) }
        return response
    }
}
