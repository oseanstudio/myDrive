import Foundation

@MainActor final class BlipMacClient {
    struct Unavailable: Error {}
    private let iroh: Bool
    init(iroh: Bool) { self.iroh = iroh }
    private static let core = CoreBridge(environment: BlipMacPaths.environment)
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?

    func request(_ action: String, _ payload: JSON) async throws -> JSON {
        if iroh {
            var request = payload
            request["action"] = action
            let downloads = PrefStore.shared.preferences.blipDownloadDirectory ?? BlipMacPaths.defaultReceivedDirectory.path
            let bytes = try await IrohEngine.shared.exchange(JSONSerialization.data(withJSONObject: request),
                executable: Self.core.executable, profile: Paths.dataDir.appendingPathComponent("Iroh").path, downloads: downloads)
            guard let reply = try JSONSerialization.jsonObject(with: bytes) as? JSON else { throw Self.invalidReply }
            guard reply.bool("ok") else { throw CoreError(message: reply.str("error")) }
            return reply
        }
        let reply = try await Self.core.call(action: "blip.native." + action,
            request: ["payload": payload], timeout: 30)
        guard let result = reply as? JSON else { throw Self.invalidReply }
        return result
    }

    func poll(checkHandoff: Bool = false) async throws -> JSON {
        if iroh { return try await request("poll", [:]) }
        if process?.isRunning != true {
            stop()
            let child = Process()
            let requests = Pipe(), replies = Pipe()
            child.executableURL = Self.core.executable
            child.environment = BlipMacPaths.environment
            child.arguments = ["--blip-mac-poll"]
            child.standardInput = requests
            child.standardOutput = replies
            child.standardError = FileHandle.nullDevice
            try child.run()
            process = child
            input = requests.fileHandleForWriting
            output = replies.fileHandleForReading
        }
        guard let input, let output else { throw Self.invalidReply }
        let bytes: Data
        do {
            try input.write(contentsOf: Data((checkHandoff ? "POLL_HANDOFF\n" : "POLL\n").utf8))
            bytes = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do { continuation.resume(returning: try Self.readReply(output)) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        } catch {
            stop()
            throw error
        }
        guard let reply = (try? JSONSerialization.jsonObject(with: bytes)) as? JSON else {
            stop()
            throw Self.invalidReply
        }
        guard reply.bool("ok"), let result = reply["data"] as? JSON else {
            if reply.bool("unavailable") { throw Unavailable() }
            throw CoreError(message: reply.str("error"))
        }
        return result
    }

    func stop() {
        try? input?.close()
        input = nil
        output = nil
        process = nil
    }

    nonisolated private static var invalidReply: CoreError {
        CoreError(message: "Blip returned an unreadable response. Wait a moment and try again.")
    }

    nonisolated static func readReply(_ handle: FileHandle) throws -> Data {
        var reply = Data()
        while reply.count < 64 * 1024 * 1024 {
            let bytes = handle.availableData
            guard !bytes.isEmpty else { break }
            reply.append(bytes)
            if bytes.last == 10 { return reply }
        }
        throw Self.invalidReply
    }
}
