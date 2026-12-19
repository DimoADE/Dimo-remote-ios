import Foundation

/// A shareable display or single window reported by `GET /api/v1/remote-screen/sources`.
public struct RemoteScreenSource: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let kind: String // "display" | "window"
    public let title: String
    public let appName: String
    public let width: Int
    public let height: Int
    public let x: Double
    public let y: Double

    public var isDisplay: Bool { kind == "display" }
    public var displayTitle: String {
        if isDisplay { return title }
        if title.isEmpty || title.caseInsensitiveCompare(appName) == .orderedSame {
            return appName
        }
        return "\(appName) · \(title)"
    }
    public var menuSubtitle: String? {
        if isDisplay {
            return width > 0 && height > 0 ? "\(width) × \(height)" : nil
        }
        if title.isEmpty || title.caseInsensitiveCompare(appName) == .orderedSame {
            return nil
        }
        return title
    }
}

public struct RemoteScreenSourcesResponse: Codable, Equatable, Sendable {
    public let screenRecordingGranted: Bool
    public let accessibilityGranted: Bool
    public let displays: [RemoteScreenSource]
    public let windows: [RemoteScreenSource]

    public var allSources: [RemoteScreenSource] {
        displays + windows
    }
}

/// Decoded binary packet from `/api/v1/remote-screen/ws` ("DS" header + H.264 Annex-B payload).
public struct RemoteScreenFramePacket: Equatable, Sendable {
    public let version: UInt8
    public let codec: UInt8
    public let isKeyframe: Bool
    public let width: Int
    public let height: Int
    public let seq: UInt32
    public let timestampMs: UInt64
    public let payload: Data

    public static let headerLength = 26

    public static func parse(_ data: Data) -> RemoteScreenFramePacket? {
        guard data.count > headerLength else { return nil }
        let bytes = [UInt8](data.prefix(headerLength))
        guard bytes[0] == 0x44, bytes[1] == 0x53, bytes[2] == 1 else { return nil }
        let codec = bytes[3]
        let isKeyframe = (bytes[4] & 1) != 0
        let width = Int(UInt16(bytes[6]) << 8 | UInt16(bytes[7]))
        let height = Int(UInt16(bytes[8]) << 8 | UInt16(bytes[9]))
        let seq = UInt32(bytes[10]) << 24 | UInt32(bytes[11]) << 16 | UInt32(bytes[12]) << 8 | UInt32(bytes[13])
        var ts: UInt64 = 0
        for i in 14..<22 {
            ts = (ts << 8) | UInt64(bytes[i])
        }
        let payloadLen = Int(UInt32(bytes[22]) << 24 | UInt32(bytes[23]) << 16 | UInt32(bytes[24]) << 8 | UInt32(bytes[25]))
        guard payloadLen > 0, data.count >= headerLength + payloadLen else { return nil }
        let payload = data.subdata(in: headerLength..<(headerLength + payloadLen))
        return RemoteScreenFramePacket(
            version: bytes[2],
            codec: codec,
            isKeyframe: isKeyframe,
            width: width,
            height: height,
            seq: seq,
            timestampMs: ts,
            payload: payload
        )
    }
}

/// Splits an Annex-B byte stream (`00 00 00 01` or `00 00 01`) into raw NAL units without start codes.
public enum H264AnnexBParser {
    public static func splitNALUnits(_ data: Data) -> [Data] {
        data.withUnsafeBytes { rawBuf -> [Data] in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return [] }
            let count = rawBuf.count
            var result: [Data] = []
            result.reserveCapacity(4)
            var i = 0
            var currentStart = -1

            while i < count {
                if ptr[i] == 0 {
                    let is4 = i + 3 < count && ptr[i + 1] == 0 && ptr[i + 2] == 0 && ptr[i + 3] == 1
                    let is3 = !is4 && i + 2 < count && ptr[i + 1] == 0 && ptr[i + 2] == 1
                    if is4 || is3 {
                        if currentStart >= 0 && currentStart < i {
                            result.append(data.subdata(in: currentStart..<i))
                        }
                        i += is4 ? 4 : 3
                        currentStart = i
                        continue
                    }
                }
                i += 1
            }
            if currentStart >= 0 && currentStart < count {
                result.append(data.subdata(in: currentStart..<count))
            }
            return result
        }
    }
}
