import Foundation
import RoachNetCore

enum DeveloperAssistAudience: Equatable {
    case local
    case hosted(sharesOpenFile: Bool)

    static func of(_ model: String, isHostedModel: (String) -> Bool, openFileAllowed: Bool) -> DeveloperAssistAudience {
        isHostedModel(model) ? .hosted(sharesOpenFile: openFileAllowed) : .local
    }

    var isHosted: Bool { self != .local }

    var getsOpenFile: Bool {
        switch self {
        case .local:
            return true
        case .hosted(let sharesOpenFile):
            return sharesOpenFile
        }
    }
}

struct DeveloperAssistReply: Equatable {
    let text: String
    let model: String
    let audience: DeveloperAssistAudience
}

struct DeveloperAssistOpenFileWithheld: LocalizedError, Equatable {
    var errorDescription: String? {
        "This needs the open file, and cloud models get Dev's open file only when you allow it in Settings › RoachClaw."
    }
}

struct DeveloperAssistOpenFile: Equatable {
    let path: String
    let text: String
}

enum DeveloperAssistPrompt {
    static func status(for reply: DeveloperAssistReply, hadOpenFile: Bool, usedMemories: Bool) -> String {
        if hadOpenFile && !reply.audience.getsOpenFile {
            return "RoachClaw replied through a cloud model, without the open file. Settings › RoachClaw can allow it."
        }
        return usedMemories ? "RoachClaw replied, using RoachBrain memories as context." : "RoachClaw replied."
    }

    static let openFileStaysHere =
        "A file is open in Dev. It stays on this Mac: cloud models get Dev's open file only when the person allows it."

    static func assist(
        mode: DeveloperAssistMode,
        memoryBlock: String,
        wikiBlock: String,
        openFile: DeveloperAssistOpenFile?,
        request: String,
        audience: DeveloperAssistAudience
    ) -> String {
        let fileContext: String
        if let openFile {
            fileContext =
                audience.getsOpenFile
                ? """
                Current file: \(openFile.path)

                ```text
                \(openFile.text)
                ```
                """
                : openFileStaysHere
        } else {
            fileContext = "No file is open right now."
        }

        return """
            You are assisting inside RoachNet Dev Studio.

            Current assist mode: \(mode.rawValue)
            Mode contract:
            \(mode.instruction)

            \(memoryBlock.isEmpty ? "" : """
            \(memoryBlock)

            Use the RoachBrain notes only if they help this request stay concrete.
            """)

            \(wikiBlock.isEmpty ? "" : """
            \(wikiBlock)

            Read the compiled wiki as durable local context, not as unquestioned truth.
            """)

            \(RoachBrainWikiStore.operatorProtocolBlock())

            \(RoachBrainWikiStore.researchProtocolBlock())

            \(fileContext)

            Request:
            \(request)

            Keep the answer concrete, implementation-ready, and shaped to the current assist mode.
            """
    }

    static func inline(
        path: String,
        language: String,
        project: String,
        directive: String?,
        memoryBlock: String,
        wikiBlock: String,
        opening: String,
        tail: String,
        audience: DeveloperAssistAudience
    ) -> String? {
        guard audience.getsOpenFile else { return nil }
        return """
            You are generating an inline completion inside RoachNet Dev Studio.

            Return only the code or text that should be inserted directly into the open editor.
            Do not explain anything.
            Do not use markdown fences.
            Keep the completion compact and faithful to the file's existing style.
            \(directive == nil
            ? "If the file looks complete, return one short next-step comment using the file's own comment style."
            : "An explicit inline prompt directive was written at the end of the file. Answer that directive and assume the directive line itself will be replaced by your returned code or text.")

            File: \(path)
            Language: \(language)
            Project: \(project)

            \(directive.map { """
            Inline prompt directive:
            \($0)
            """ } ?? "")

            \(memoryBlock.isEmpty ? "" : """
            Local memory:
            \(memoryBlock)
            """)

            \(wikiBlock.isEmpty ? "" : """
            Compiled RoachBrain wiki:
            \(wikiBlock)
            """)

            Buffer opening:
            ```text
            \(opening)
            ```

            Buffer tail:
            ```text
            \(tail)
            ```
            """
    }
}

@MainActor
enum DeveloperAssistFlow {
    static func run(
        selected: String,
        cloudModel: (_ excluding: String) -> String?,
        warmingUp: Bool,
        isCloudModel: (String) -> Bool,
        isHostedModel: (String) -> Bool,
        openFileAllowed: Bool,
        compose: (DeveloperAssistAudience) -> String?,
        send: (_ model: String, _ prompt: String, _ audience: DeveloperAssistAudience, _ timeout: TimeInterval)
            async throws -> String
    ) async throws -> DeveloperAssistReply {
        struct Ask {
            let prompt: String
            let audience: DeveloperAssistAudience
        }
        func ask(_ model: String) -> Ask? {
            let audience = DeveloperAssistAudience.of(
                model, isHostedModel: isHostedModel, openFileAllowed: openFileAllowed)
            guard let prompt = compose(audience)?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty
            else { return nil }
            return Ask(prompt: prompt, audience: audience)
        }

        var primary = selected
        if warmingUp, let cloud = cloudModel(selected), ask(cloud) != nil {
            primary = cloud
        }
        do {
            guard let request = ask(primary) else { throw DeveloperAssistOpenFileWithheld() }
            let answer = try await send(primary, request.prompt, request.audience, isCloudModel(primary) ? 45 : 30)
            return DeveloperAssistReply(text: answer, model: primary, audience: request.audience)
        } catch {
            guard !isCloudModel(primary), let fallback = cloudModel(primary), let request = ask(fallback) else {
                throw error
            }
            let answer = try await send(fallback, request.prompt, request.audience, 45)
            return DeveloperAssistReply(text: answer, model: fallback, audience: request.audience)
        }
    }
}

enum DeveloperAssistMemory {
    @discardableResult
    static func remember(
        storagePath: String, title: String, request: String, reply: DeveloperAssistReply, tags: [String]
    ) throws -> RoachBrainMemory {
        try RoachBrainStore.capture(
            storagePath: storagePath,
            title: title,
            body: """
                Request:
                \(request)

                Response:
                \(reply.text)
                """,
            source: "Dev Studio Assist",
            tags: tags + ["dev-assist", reply.model]
        )
    }
}
