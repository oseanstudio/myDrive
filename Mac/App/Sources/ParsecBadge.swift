import Foundation
import Vision

enum ParsecBadge {
    /// Accept one recent badge for a known, exact Blip device.
    static func match(_ values: [String], owner: String, recipients: [String], now: Date = .now) -> String? {
        guard BlipPolicy.exactPeer(owner) else { return nil }
        let current = Int64(now.timeIntervalSince1970) / 30
        let peers = Set(values.compactMap { value -> String? in
            let fields = value.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 4, fields[0] == "mydrive-parsec-v1",
                  let account = uuid(fields[1]), let device = uuid(fields[2]),
                  let interval = Int64(fields[3]), (current - 10...current + 1).contains(interval) else { return nil }
            return account.uuidString.lowercased() + ":" + device.uuidString.lowercased()
        })
        guard peers.count == 1, let peer = peers.first, peer != owner.lowercased(),
              recipients.contains(where: { $0.lowercased() == peer }) else { return nil }
        return peer
    }

    private static func uuid(_ hex: Substring) -> UUID? {
        guard hex.utf8.count == 32,
              hex.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let bytes = Array(hex.utf8)
        let blocks = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32]
        return UUID(uuidString: blocks.map { String(decoding: bytes[$0], as: UTF8.self) }.joined(separator: "-"))
    }

    enum Screenshot: Sendable {
        case clipboard(Data)
        case file(URL)
    }

    static func read(_ screenshot: Screenshot) throws -> [String] {
        let handler: VNImageRequestHandler
        switch screenshot {
        case .clipboard(let data): handler = VNImageRequestHandler(data: data, options: [:])
        case .file(let url): handler = VNImageRequestHandler(url: url, options: [:])
        }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try handler.perform([request])
        return request.results?.compactMap(\.payloadStringValue) ?? []
    }
}
