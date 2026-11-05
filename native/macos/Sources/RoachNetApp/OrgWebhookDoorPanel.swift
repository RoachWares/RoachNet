import AppKit
import RoachNetCore
import RoachNetDesign
import SwiftUI

struct OrgDeskWebhookDoor: Decodable, Equatable {
    struct Call: Decodable, Equatable {
        let at: String?
        let status: Int
        let outcome: String
        let routineId: String?
    }

    let enabled: Bool
    let port: Int
    let open: Bool
    let boundPort: Int?
    let address: String?
    let error: String?
    let recent: [Call]
}

struct OrgWebhookSigning: Identifiable, Hashable {
    let mode: String
    let label: String
    var id: String { mode }
}

struct OrgWebhookSecret: Identifiable, Equatable {
    let routineID: String
    let title: String
    let mode: String
    let secret: String
    var id: String { routineID }
}

enum OrgWebhookWords {
    static let defaultPort = 38117
    static let signings = [
        OrgWebhookSigning(mode: "hmac_sha256", label: "HMAC signature (recommended)"),
        OrgWebhookSigning(mode: "bearer", label: "Bearer token"),
    ]

    static func signing(_ mode: String?) -> String {
        switch mode ?? "bearer" {
        case "hmac_sha256": return "HMAC signature"
        case "bearer": return "Bearer token"
        default: return "Unsigned"
        }
    }

    static func doorTakes(_ trigger: OrgDeskRoutineTrigger) -> Bool {
        trigger.kind == "webhook" && trigger.publicId != nil
            && ["bearer", "hmac_sha256"].contains(trigger.signingMode ?? "bearer")
    }

    static func path(_ trigger: OrgDeskRoutineTrigger) -> String? {
        trigger.publicId.map { "/hooks/\($0)" }
    }

    static func triggers(_ routine: OrgDeskRoutine, adding signing: String? = nil, removing triggerID: String? = nil)
        -> [[String: String]]
    {
        var list = routine.triggers.filter { $0.id != triggerID }.map { ["id": $0.id, "kind": $0.kind] }
        if let signing { list.append(["kind": "webhook", "signingMode": signing, "label": "Webhook"]) }
        return list
    }

    static func port(_ text: String) -> Int? {
        guard let value = Int(text.trimmingCharacters(in: .whitespaces)), value == 0 || (1024...65535).contains(value)
        else { return nil }
        return value
    }

    static func outcome(_ raw: String) -> String {
        switch raw {
        case "accepted": return "taken"
        case "refused": return "wrong signature or token"
        case "unsigned": return "unsigned trigger"
        case "unknown": return "no such address"
        case "web_page": return "sent by a web page"
        case "too_large": return "too large"
        case "limited": return "over the limit"
        case "not_accepted": return "the routine or trigger is off"
        case "bad_request": return "unreadable call"
        default: return "failed"
        }
    }

    static func howToSign(_ mode: String) -> String {
        mode == "hmac_sha256"
            ? "Senders add X-RoachNet-Timestamp (the time in Unix seconds) and X-RoachNet-Signature: sha256= followed by the hex HMAC-SHA256, keyed with this secret, of the timestamp, a period, and the body."
            : "Senders add Authorization: Bearer followed by this secret."
    }

    @MainActor
    static func copy(_ text: String, concealed: Bool = false) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if concealed {
            pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        }
    }
}

@MainActor
final class OrgWebhookDoorStore: ObservableObject {
    @Published var status: OrgDeskWebhookDoor?
    @Published var portText = ""
    @Published var newSecret: OrgWebhookSecret?
    @Published var message: String?
    @Published var errorMessage: String?

    private let decoder = JSONDecoder()

    func load(using config: RoachNetInstallerConfig) async {
        do {
            let data = try await ManagedAppRuntimeBridge.shared.orgRequest(using: config, path: "/api/org/webhook-door")
            show(try decoder.decode(OrgDeskWebhookDoor.self, from: data))
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func set(enabled: Bool? = nil, port: Int? = nil, using config: RoachNetInstallerConfig) async {
        var body: [String: Any] = [:]
        if let enabled { body["enabled"] = enabled }
        if let port { body["port"] = port }
        do {
            let json = try JSONSerialization.data(withJSONObject: body)
            let data = try await ManagedAppRuntimeBridge.shared.orgRequest(
                using: config, path: "/api/org/webhook-door", method: "PUT", jsonBody: json)
            let door = try decoder.decode(OrgDeskWebhookDoor.self, from: data)
            show(door)
            message =
                door.open
                ? "The webhook door is open on port \(door.boundPort ?? door.port)." : "The webhook door is shut."
            errorMessage = nil
        } catch {
            message = nil
            errorMessage = error.localizedDescription
        }
    }

    func addWebhook(
        to routine: OrgDeskRoutine, signing: String, company cid: String, board: OrgBoardStore,
        using config: RoachNetInstallerConfig
    ) async {
        struct Saved: Decodable {
            struct Secret: Decodable {
                let triggerId: String
                let secret: String
            }
            let webhookSecrets: [Secret]
        }
        do {
            let body = try JSONSerialization.data(withJSONObject: [
                "triggers": OrgWebhookWords.triggers(routine, adding: signing)
            ])
            let data = try await ManagedAppRuntimeBridge.shared.orgRequest(
                using: config, path: "/api/org/companies/\(cid)/routines/\(routine.id)",
                method: "PATCH", jsonBody: body)
            if let secret = try decoder.decode(Saved.self, from: data).webhookSecrets.first?.secret {
                newSecret = OrgWebhookSecret(routineID: routine.id, title: routine.title, mode: signing, secret: secret)
            }
            message = "\(routine.title) has a webhook. Copy its secret now; it isn't shown again."
            errorMessage = nil
            await board.load(.routines, company: cid, using: config)
        } catch {
            message = nil
            errorMessage = error.localizedDescription
        }
    }

    func removeWebhook(
        _ trigger: OrgDeskRoutineTrigger, from routine: OrgDeskRoutine, company cid: String, board: OrgBoardStore,
        using config: RoachNetInstallerConfig
    ) async {
        do {
            let body = try JSONSerialization.data(withJSONObject: [
                "triggers": OrgWebhookWords.triggers(routine, removing: trigger.id)
            ])
            _ = try await ManagedAppRuntimeBridge.shared.orgRequest(
                using: config, path: "/api/org/companies/\(cid)/routines/\(routine.id)",
                method: "PATCH", jsonBody: body)
            if newSecret?.routineID == routine.id { newSecret = nil }
            message = "\(routine.title)'s webhook is gone, with its address and secret."
            errorMessage = nil
            await board.load(.routines, company: cid, using: config)
        } catch {
            message = nil
            errorMessage = error.localizedDescription
        }
    }

    private func show(_ door: OrgDeskWebhookDoor) {
        status = door
        if OrgWebhookWords.port(portText) == nil || portText.isEmpty { portText = String(door.port) }
    }
}

struct OrgWebhookDoorPanel: View {
    @ObservedObject var door: OrgWebhookDoorStore
    let routines: [OrgDeskRoutine]
    let config: RoachNetInstallerConfig

    private var typedPort: Int? { OrgWebhookWords.port(door.portText) }

    var body: some View {
        RoachPanel {
            VStack(alignment: .leading, spacing: 12) {
                if let secret = door.newSecret { secretBox(secret) }
                HStack(spacing: 12) {
                    RoachKicker("Webhook door")
                    RoachTag(
                        door.status?.open == true ? "Open" : "Shut",
                        accent: door.status?.open == true ? RoachPalette.green : RoachPalette.muted)
                    Spacer()
                    Button("Refresh") { Task { await door.load(using: config) } }
                        .buttonStyle(RoachSecondaryButtonStyle())
                    Toggle(
                        "Open the door",
                        isOn: Binding(
                            get: { door.status?.enabled ?? false },
                            set: { on in Task { await door.set(enabled: on, port: on ? typedPort : nil, using: config) }
                            }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(door.status == nil || (typedPort == nil && door.status?.enabled != true))
                    .accessibilityIdentifier("org.webhookDoor.open")
                }
                Text(
                    "A listener of its own on this Mac for routines' signed webhook calls, shut until you open it. RoachNet doesn't put it on the internet: point a tunnel you run at the address below, and senders call your tunnel's address followed by a trigger's path. Unsigned triggers aren't taken."
                )
                .font(.roach(size: 11))
                .foregroundStyle(RoachPalette.muted)
                .fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .bottom, spacing: 12) {
                    RoachInlineField(
                        title: "Port", value: $door.portText, placeholder: String(OrgWebhookWords.defaultPort)
                    )
                    .frame(width: 130)
                    .accessibilityIdentifier("org.webhookDoor.port")
                    Button("Use this port") { Task { await door.set(port: typedPort, using: config) } }
                        .buttonStyle(RoachSecondaryButtonStyle())
                        .disabled(typedPort == nil || typedPort == door.status?.port)
                        .padding(.bottom, 4)
                    if let address = door.status?.address {
                        Text(address)
                            .font(.roach(size: 12, design: .monospaced))
                            .foregroundStyle(RoachPalette.text)
                            .textSelection(.enabled)
                            .padding(.bottom, 6)
                        Button("Copy address") {
                            OrgWebhookWords.copy(address)
                            door.message = "Copied the door's address. Point your tunnel at it."
                        }
                        .buttonStyle(RoachSecondaryButtonStyle())
                        .padding(.bottom, 4)
                    }
                }
                if typedPort == nil, !door.portText.isEmpty {
                    Text("A port is 0 (any free port) or a number from 1024 to 65535.")
                        .font(.roach(size: 11))
                        .foregroundStyle(RoachPalette.bronze)
                }
                if let problem = door.errorMessage ?? door.status?.error {
                    Text(problem)
                        .font(.roach(size: 11))
                        .foregroundStyle(RoachPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let message = door.message {
                    Text(message)
                        .font(.roach(size: 11))
                        .foregroundStyle(RoachPalette.green)
                }
                Text("Each call is at most 1 MB. A trigger takes 30 calls a minute, and the door 120 in all.")
                    .font(.roach(size: 11))
                    .foregroundStyle(RoachPalette.muted)
                recentCalls
            }
        }
    }

    @ViewBuilder
    private var recentCalls: some View {
        let calls = Array((door.status?.recent ?? []).prefix(8))
        if !calls.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Recent calls")
                    .font(.roach(size: 11, weight: .semibold))
                    .foregroundStyle(RoachPalette.muted)
                ForEach(Array(calls.enumerated()), id: \.offset) { _, call in
                    HStack(spacing: 8) {
                        RoachTag(
                            String(call.status), accent: call.status == 202 ? RoachPalette.green : RoachPalette.bronze)
                        Text(line(call))
                            .font(.roach(size: 11))
                            .foregroundStyle(RoachPalette.text)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("org.webhookDoor.recent")
        }
    }

    private func line(_ call: OrgDeskWebhookDoor.Call) -> String {
        let routine =
            routines.first { $0.id == call.routineId }?.title
            ?? (call.routineId == nil ? "Unknown address" : "A removed routine")
        var parts = [routine, OrgWebhookWords.outcome(call.outcome)]
        if let when = OrgDeskFormat.relative(call.at) { parts.append(when) }
        return parts.joined(separator: " · ")
    }

    private func secretBox(_ secret: OrgWebhookSecret) -> some View {
        RoachInsetPanel {
            VStack(alignment: .leading, spacing: 8) {
                RoachKicker("\(secret.title): webhook secret")
                Text(secret.secret)
                    .font(.roach(size: 12, design: .monospaced))
                    .foregroundStyle(RoachPalette.text)
                    .textSelection(.enabled)
                    .accessibilityLabel("Webhook secret")
                Text(OrgWebhookWords.howToSign(secret.mode))
                    .font(.roach(size: 11))
                    .foregroundStyle(RoachPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Text(
                    "RoachNet shows a secret once. Keep it in the sender's settings; if it's lost, remove the webhook and add a new one."
                )
                .font(.roach(size: 11))
                .foregroundStyle(RoachPalette.bronze)
                .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("Copy secret") {
                        OrgWebhookWords.copy(secret.secret, concealed: true)
                        door.message = "Copied \(secret.title)'s webhook secret."
                    }
                    .buttonStyle(RoachPrimaryButtonStyle())
                    Button("Done") { door.newSecret = nil }
                        .buttonStyle(RoachSecondaryButtonStyle())
                }
            }
        }
        .accessibilityIdentifier("org.webhookDoor.secret")
    }
}

struct OrgRoutineWebhookLine: View {
    let routine: OrgDeskRoutine
    @ObservedObject var door: OrgWebhookDoorStore
    @ObservedObject var board: OrgBoardStore
    let companyID: String
    let config: RoachNetInstallerConfig

    @State private var confirmingRemoval = false

    private var webhook: OrgDeskRoutineTrigger? { routine.triggers.first { $0.kind == "webhook" } }

    var body: some View {
        HStack(spacing: 8) {
            if let webhook {
                let taken = OrgWebhookWords.doorTakes(webhook)
                RoachTag(
                    OrgWebhookWords.signing(webhook.signingMode),
                    accent: taken ? RoachPalette.cyan : RoachPalette.bronze)
                if let path = OrgWebhookWords.path(webhook) {
                    Text(path)
                        .font(.roach(size: 11, design: .monospaced))
                        .foregroundStyle(RoachPalette.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Button("Copy path") {
                        OrgWebhookWords.copy(path)
                        door.message =
                            "Copied \(routine.title)'s webhook path. Senders call your tunnel's address followed by it."
                    }
                    .buttonStyle(RoachSecondaryButtonStyle())
                    .controlSize(.small)
                }
                if !taken {
                    Text("The webhook door only takes signed triggers.")
                        .font(.roach(size: 11))
                        .foregroundStyle(RoachPalette.bronze)
                }
                Button("Remove webhook") { confirmingRemoval = true }
                    .buttonStyle(RoachSecondaryButtonStyle())
                    .controlSize(.small)
                    .confirmationDialog("Remove \(routine.title)'s webhook?", isPresented: $confirmingRemoval) {
                        Button("Remove webhook", role: .destructive) {
                            Task {
                                await door.removeWebhook(
                                    webhook, from: routine, company: companyID, board: board, using: config)
                            }
                        }
                    } message: {
                        Text("Its address and secret stop working. A new webhook gets a new address and secret.")
                    }
            } else {
                Menu("Add webhook") {
                    ForEach(OrgWebhookWords.signings) { signing in
                        Button(signing.label) {
                            Task {
                                await door.addWebhook(
                                    to: routine, signing: signing.mode, company: companyID, board: board, using: config)
                            }
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityIdentifier("org.routine.\(routine.id).webhook")
            }
        }
    }
}
