import Foundation
import Testing
@testable import CompanionCore

@Test func remoteScreenFramePacketParsesValidHeaderAndPayload() {
    var raw = Data()
    raw.append(contentsOf: [0x44, 0x53, 1, 1, 1, 0]) // magic "DS", v1, H264, keyframe
    var w = UInt16(1280).bigEndian
    var h = UInt16(720).bigEndian
    var seq = UInt32(7).bigEndian
    var ts = UInt64(1_700_000_000_000).bigEndian
    let payload = Data([0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1F])
    var len = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &w) { raw.append(contentsOf: $0) }
    withUnsafeBytes(of: &h) { raw.append(contentsOf: $0) }
    withUnsafeBytes(of: &seq) { raw.append(contentsOf: $0) }
    withUnsafeBytes(of: &ts) { raw.append(contentsOf: $0) }
    withUnsafeBytes(of: &len) { raw.append(contentsOf: $0) }
    raw.append(payload)

    let parsed = RemoteScreenFramePacket.parse(raw)
    #expect(parsed != nil)
    #expect(parsed?.width == 1280)
    #expect(parsed?.height == 720)
    #expect(parsed?.seq == 7)
    #expect(parsed?.isKeyframe == true)
    #expect(parsed?.payload == payload)
}

@Test func h264AnnexBSplitterExtractsSPS_PPS_AndIDR() {
    let stream = Data([
        0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00,
        0x00, 0x00, 0x00, 0x01, 0x68, 0xCE,
        0x00, 0x00, 0x01, 0x65, 0x88, 0x84,
    ])
    let nalus = H264AnnexBParser.splitNALUnits(stream)
    #expect(nalus.count == 3)
    #expect(nalus[0] == Data([0x67, 0x42, 0x00]))
    #expect(nalus[1] == Data([0x68, 0xCE]))
    #expect(nalus[2] == Data([0x65, 0x88, 0x84]))
}
