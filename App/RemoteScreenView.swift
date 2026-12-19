import AVFoundation
import CompanionCore
import CoreMedia
import Observation
import SwiftUI
import UIKit

// MARK: - Zero-Buffer Hardware H.264 Display Layer (AVSampleBufferDisplayLayer)

final class H264SampleBufferView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    private let decodeLock = NSLock()
    private nonisolated(unsafe) var cachedRenderer: AVSampleBufferVideoRenderer?
    private nonisolated(unsafe) var formatDescription: CMVideoFormatDescription?
    private nonisolated(unsafe) var spsData: Data?
    private nonisolated(unsafe) var ppsData: Data?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspect
        cachedRenderer = displayLayer.sampleBufferRenderer
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func reset() {
        decodeLock.lock()
        spsData = nil
        ppsData = nil
        formatDescription = nil
        decodeLock.unlock()
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    /// Thread-safe zero-buffer H.264 Annex-B enqueue (called directly from background WS thread
    /// so SwiftUI `@MainActor` never contends with 60-90fps video frames).
    nonisolated func enqueue(annexB: Data, isKeyframe: Bool, timestampMs: UInt64 = 0) {
        let nalus = H264AnnexBParser.splitNALUnits(annexB)
        guard !nalus.isEmpty else { return }

        var avccData = Data()
        avccData.reserveCapacity(annexB.count)
        var formatChanged = false

        decodeLock.lock()
        for nalu in nalus {
            guard let firstByte = nalu.first else { continue }
            let naluType = firstByte & 0x1F
            if naluType == 7 {
                if spsData != nalu {
                    spsData = nalu
                    formatChanged = true
                }
                continue
            }
            if naluType == 8 {
                if ppsData != nalu {
                    ppsData = nalu
                    formatChanged = true
                }
                continue
            }
            if naluType == 6 || naluType == 9 {
                continue
            }
            var lenBE = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &lenBE) { avccData.append(contentsOf: $0) }
            avccData.append(nalu)
        }

        if formatChanged || formatDescription == nil {
            rebuildFormatDescriptionLocked()
        }
        let fmt = formatDescription
        decodeLock.unlock()

        guard let fmt, !avccData.isEmpty, let renderer = cachedRenderer else { return }
        if renderer.status == .failed {
            renderer.flush()
        }
        if !renderer.isReadyForMoreMediaData {
            if isKeyframe {
                renderer.flush()
            } else {
                return
            }
        }

        var blockBuffer: CMBlockBuffer?
        let length = avccData.count
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return }

        let copyStatus = avccData.withUnsafeBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: length
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = length
        let pts = timestampMs > 0
            ? CMTime(value: Int64(timestampMs), timescale: 1000)
            : .zero
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )

        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: fmt,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
            if !isKeyframe {
                CFDictionarySetValue(
                    dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
        }

        renderer.enqueue(sampleBuffer)
    }

    nonisolated private func rebuildFormatDescriptionLocked() {
        guard let sps = spsData, let pps = ppsData else { return }
        sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsBase = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsRaw.bindMemory(to: UInt8.self).baseAddress
                else { return }
                let pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                let sizes: [Int] = [sps.count, pps.count]
                var desc: CMVideoFormatDescription?
                let st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc
                )
                if st == noErr {
                    formatDescription = desc
                }
            }
        }
    }
}

private final class VideoViewBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var view: H264SampleBufferView?
    private var lastKeyframe: (payload: Data, timestampMs: UInt64)?

    init(view: H264SampleBufferView?) {
        self.view = view
    }

    func set(_ newView: H264SampleBufferView?) {
        lock.lock()
        let changed = (view !== newView)
        view = newView
        let cached = changed ? lastKeyframe : nil
        lock.unlock()
        if let newView, let cached {
            newView.enqueue(annexB: cached.payload, isKeyframe: true, timestampMs: cached.timestampMs)
        }
    }

    func clearCache() {
        lock.lock()
        lastKeyframe = nil
        lock.unlock()
    }

    func enqueue(payload: Data, isKeyframe: Bool, timestampMs: UInt64) {
        lock.lock()
        if isKeyframe {
            lastKeyframe = (payload, timestampMs)
        }
        let target = view
        lock.unlock()
        target?.enqueue(annexB: payload, isKeyframe: isKeyframe, timestampMs: timestampMs)
    }
}

private struct RemoteVideoSurface: UIViewRepresentable {
    let controller: RemoteScreenController

    func makeUIView(context: Context) -> H264SampleBufferView {
        let view = H264SampleBufferView()
        controller.attachVideoView(view)
        return view
    }

    func updateUIView(_ uiView: H264SampleBufferView, context: Context) {
        controller.attachVideoView(uiView)
    }
}

// MARK: - Remote Screen Session Controller

struct RemoteCursorContext: Equatable, Sendable {
    enum Kind: String, Sendable {
        case none
        case textInput
        case textSelect
        case file
        case button
        case titleBar
    }

    let kind: Kind
    let label: String
    let isPassword: Bool

    static let empty = RemoteCursorContext(kind: .none, label: "", isPassword: false)
}

enum RemoteScreenQuality: String, CaseIterable, Sendable {
    case smooth = "流畅"
    case hd = "高清"
    case retina = "原画"

    var next: RemoteScreenQuality {
        switch self {
        case .hd: return .retina
        case .retina: return .smooth
        case .smooth: return .hd
        }
    }

    func streamParams(isCloudRelay: Bool) -> (maxWidth: Int, fps: Int, bitrate: Int) {
        if isCloudRelay {
            switch self {
            case .smooth: return (960, 60, 1_500_000)
            case .hd: return (1280, 60, 2_800_000)
            case .retina: return (1600, 60, 4_500_000)
            }
        }
        switch self {
        case .smooth: return (1280, 90, 4_500_000)
        case .hd: return (1920, 90, 10_000_000)
        case .retina: return (2560, 60, 16_000_000)
        }
    }
}

@MainActor
@Observable
final class RemoteScreenController {
    let client: HostClient

    private(set) var sources: RemoteScreenSourcesResponse?
    private(set) var activeSource: RemoteScreenSource?
    private(set) var isConnecting = false
    private(set) var isConnected = false
    private(set) var errorMessage: String?
    private(set) var needsScreenPermission = false
    private(set) var screenRecordingGranted = true
    private(set) var accessibilityGranted = true
    private(set) var requestingPermissions = false
    private(set) var rttMs: Int?
    private(set) var fps: Int = 0
    private(set) var targetFps: Int = 90
    private(set) var quality: RemoteScreenQuality = .hd
    private(set) var cursorContext: RemoteCursorContext = .empty
    private(set) var videoSize: CGSize = CGSize(width: 1920, height: 1080)
    var trackpadMode = true

    private weak var videoView: H264SampleBufferView?
    private var videoViewBox: VideoViewBox?
    private let wsSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.networkServiceType = .responsiveAV
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 10
        return URLSession(configuration: config)
    }()
    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var framesInWindow = 0
    private var fpsWindowStart = Date()

    var isCloudRelay: Bool { client.isCloudRelay }

    init(client: HostClient) {
        self.client = client
        self.quality = client.isCloudRelay ? .smooth : .hd
        self.targetFps = self.quality.streamParams(isCloudRelay: client.isCloudRelay).fps
    }

    func attachVideoView(_ view: H264SampleBufferView) {
        videoView = view
        videoViewBox?.set(view)
        if isConnected {
            sendJSON(["type": "requestKeyFrame"])
        }
    }

    func start() async {
        isConnecting = true
        errorMessage = nil
        needsScreenPermission = false
        do {
            let fetched = try await client.remoteScreenSources()
            sources = fetched
            screenRecordingGranted = fetched.screenRecordingGranted
            accessibilityGranted = fetched.accessibilityGranted
            if !fetched.screenRecordingGranted {
                needsScreenPermission = true
                isConnecting = false
                return
            }
            let initial = activeSource ?? fetched.displays.first ?? fetched.windows.first
            activeSource = initial
            connectWebSocket(source: initial)
        } catch {
            errorMessage = "无法获取远程屏幕源：\(error.localizedDescription)"
            isConnecting = false
        }
    }

    func requestHostPermissions(_ scope: String = "all") async {
        requestingPermissions = true
        defer { requestingPermissions = false }
        if let result = try? await client.requestRemoteScreenPermissions(permission: scope) {
            screenRecordingGranted = result.screenRecordingGranted
            accessibilityGranted = result.accessibilityGranted
            if result.screenRecordingGranted && needsScreenPermission {
                await start()
            }
        }
    }

    func refreshSources() async {
        if let fetched = try? await client.remoteScreenSources() {
            sources = fetched
            screenRecordingGranted = fetched.screenRecordingGranted
            accessibilityGranted = fetched.accessibilityGranted
            if fetched.screenRecordingGranted && needsScreenPermission {
                await start()
            }
        }
    }

    func switchSource(_ source: RemoteScreenSource) {
        activeSource = source
        videoViewBox?.clearCache()
        videoView?.reset()
        if isConnected {
            sendJSON([
                "type": "switchSource",
                "sourceKind": source.kind,
                "sourceId": source.id,
            ])
        } else {
            connectWebSocket(source: source)
        }
    }

    func stop() {
        pingTask?.cancel()
        pingTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        isConnected = false
        isConnecting = false
    }

    func cycleQuality() {
        quality = quality.next
        targetFps = quality.streamParams(isCloudRelay: client.isCloudRelay).fps
        connectWebSocket(source: activeSource)
    }

    func toggleTargetFps() {
        cycleQuality()
    }

    private var activeVideoView: H264SampleBufferView? { videoView }

    private func connectWebSocket(source: RemoteScreenSource?) {
        stop()
        isConnecting = true
        errorMessage = nil
        let params = quality.streamParams(isCloudRelay: client.isCloudRelay)
        targetFps = params.fps
        guard let req = client.remoteScreenWebSocketRequest(
            sourceKind: source?.kind ?? "display",
            sourceID: source?.id,
            maxWidth: params.maxWidth,
            fps: params.fps,
            bitrate: params.bitrate
        ) else {
            errorMessage = "无效的远程屏幕连接地址"
            isConnecting = false
            return
        }

        let task = wsSession.webSocketTask(with: req)
        wsTask = task
        task.resume()
        isConnected = true
        isConnecting = false

        let holder = VideoViewBox(view: videoView)
        videoViewBox = holder
        receiveTask = Task.detached(priority: .userInitiated) { [weak self] in
            var localFrames = 0
            var windowStart = DispatchTime.now().uptimeNanoseconds
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    switch message {
                    case .data(let data):
                        if let packet = RemoteScreenFramePacket.parse(data) {
                            holder.enqueue(
                                payload: packet.payload,
                                isKeyframe: packet.isKeyframe,
                                timestampMs: packet.timestampMs
                            )
                            localFrames += 1
                            let now = DispatchTime.now().uptimeNanoseconds
                            let elapsedSec = Double(now - windowStart) / 1_000_000_000.0
                            if elapsedSec >= 1.0 {
                                let measuredFps = Int((Double(localFrames) / elapsedSec).rounded())
                                localFrames = 0
                                windowStart = now
                                await MainActor.run { [weak self] in
                                    self?.fps = measuredFps
                                }
                            }
                        }
                    case .string(let text):
                        if let data = text.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                           let msgType = obj["type"] as? String
                        {
                            if msgType == "pong", let sentTs = obj["ts"] as? Int64 {
                                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                                let measuredRtt = max(1, Int(nowMs - sentTs))
                                await MainActor.run { [weak self] in
                                    self?.rttMs = measuredRtt
                                }
                            } else if msgType == "cursorContext" {
                                let rawKind = obj["kind"] as? String ?? "none"
                                let kind = RemoteCursorContext.Kind(rawValue: rawKind) ?? .none
                                let label = obj["label"] as? String ?? ""
                                let isPassword = obj["isPassword"] as? Bool ?? false
                                let ctx = RemoteCursorContext(kind: kind, label: label, isPassword: isPassword)
                                await MainActor.run { [weak self] in
                                    self?.cursorContext = ctx
                                }
                            }
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    if !Task.isCancelled {
                        await MainActor.run { [weak self] in
                            self?.isConnected = false
                            self?.errorMessage = "远程画面连接已断开"
                        }
                    }
                    break
                }
            }
        }
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.isConnected else { break }
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                self.sendJSON(["type": "ping", "ts": nowMs])
            }
        }
    }

    // MARK: - Pointer & Keyboard Injection

    func sendRelativeMove(dx: Double, dy: Double) {
        sendJSON(["type": "move", "dx": dx, "dy": dy])
    }

    func sendPixelMove(dxPx: Double, dyPx: Double) {
        sendJSON(["type": "move", "dxPx": dxPx, "dyPx": dyPx])
    }

    func sendMouseDown(right: Bool = false) {
        sendJSON(["type": "mouseDown", "button": right ? "right" : "left"])
    }

    func sendMouseUp(right: Bool = false) {
        sendJSON(["type": "mouseUp", "button": right ? "right" : "left"])
    }

    func sendAbsoluteMove(x: Double, y: Double) {
        sendJSON(["type": "move", "x": x, "y": y])
    }

    func sendClick(x: Double? = nil, y: Double? = nil, right: Bool = false) {
        var payload: [String: Any] = ["type": right ? "rightClick" : "click"]
        if let x, let y {
            payload["x"] = x
            payload["y"] = y
        }
        sendJSON(payload)
    }

    func sendDoubleClick(x: Double? = nil, y: Double? = nil) {
        var payload: [String: Any] = ["type": "doubleClick"]
        if let x, let y {
            payload["x"] = x
            payload["y"] = y
        }
        sendJSON(payload)
    }

    func sendScroll(dx: Double, dy: Double) {
        sendJSON(["type": "scroll", "dx": dx, "dy": dy])
    }

    func sendKey(_ key: String, modifiers: [String] = []) {
        var payload: [String: Any] = ["type": "key", "key": key]
        if !modifiers.isEmpty {
            payload["modifiers"] = modifiers
        }
        sendJSON(payload)
    }

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        sendJSON(["type": "text", "text": text])
    }

    func sendJSONKeyFrameRequest() {
        sendJSON(["type": "requestKeyFrame"])
    }

    private func sendJSON(_ object: [String: Any]) {
        guard let task = wsTask,
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8)
        else { return }
        task.send(.string(text)) { _ in }
    }
}

// MARK: - Shared Source Picker Menu Items

private struct RemoteScreenSourceMenuItems: View {
    let controller: RemoteScreenController

    var body: some View {
        if let displays = controller.sources?.displays, !displays.isEmpty {
            Section("显示器") {
                ForEach(displays) { disp in
                    Button {
                        controller.switchSource(disp)
                    } label: {
                        Text(disp.title)
                        if let sub = disp.menuSubtitle {
                            Text(sub)
                        }
                        Image(systemName: controller.activeSource?.id == disp.id ? "checkmark.circle.fill" : "display")
                    }
                }
            }
        }
        if let windows = controller.sources?.windows, !windows.isEmpty {
            Section("应用窗口") {
                ForEach(windows) { win in
                    Button {
                        controller.switchSource(win)
                    } label: {
                        Text(win.appName)
                        if let sub = win.menuSubtitle {
                            Text(sub)
                        }
                        Image(systemName: controller.activeSource?.id == win.id ? "checkmark.circle.fill" : "macwindow")
                    }
                }
            }
        }
        Button("刷新窗口列表", systemImage: "arrow.clockwise") {
            Task { await controller.refreshSources() }
        }
    }
}

// MARK: - Docked Mini Preview Card (Chat Header)

struct RemoteScreenMiniPreviewCard: View {
    let controller: RemoteScreenController
    let onExpand: () -> Void
    let onClose: () -> Void

    var body: some View {
        ZStack {
            Color(red: 0.043, green: 0.047, blue: 0.055)

            RemoteVideoSurface(controller: controller)
                .contentShape(Rectangle())
                .onTapGesture {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onExpand()
                }

            // Subtle top & bottom gradient scrims so HUD stays crisp over white desktop windows
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [Color.black.opacity(0.58), Color.black.opacity(0.0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 48)
                Spacer()
                LinearGradient(
                    colors: [Color.black.opacity(0.0), Color.black.opacity(0.52)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 36)
            }
            .allowsHitTesting(false)

            if controller.isConnecting {
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                    Text("连接远程画面…")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
            } else if controller.needsScreenPermission {
                VStack(spacing: 8) {
                    Text("需要电脑端授予「屏幕录制」权限")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                    HStack(spacing: 8) {
                        Button("在电脑上请求授权") {
                            Task { await controller.requestHostPermissions("all") }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                        .disabled(controller.requestingPermissions)

                        Button("重新检测") {
                            Task { await controller.start() }
                        }
                        .font(.caption.weight(.medium))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                .padding(12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                )
                .padding(.horizontal, 16)
            } else if let error = controller.errorMessage {
                VStack(spacing: 8) {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    Button("重试") {
                        Task { await controller.start() }
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
                .padding(12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                )
                .padding(.horizontal, 16)
            }

            VStack {
                HStack(spacing: 6) {
                    Menu {
                        RemoteScreenSourceMenuItems(controller: controller)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: controller.activeSource?.isDisplay == false ? "macwindow" : "display")
                                .font(.system(size: 10.5, weight: .medium))
                            Text(controller.activeSource?.displayTitle ?? "远程屏幕")
                                .font(.system(size: 11.5, weight: .semibold))
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                        .background(Color.black.opacity(0.55), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5))
                    }

                    Spacer(minLength: 4)

                    if controller.isConnected {
                        let rtt = controller.rttMs.map { "\($0)ms" } ?? "—"
                        HStack(spacing: 4) {
                            Circle()
                                .fill(controller.isCloudRelay ? Color(red: 1.0, green: 0.62, blue: 0.04) : Color(red: 0.19, green: 0.82, blue: 0.35))
                                .frame(width: 6, height: 6)
                            Text("\(rtt) · \(controller.fps)fps")
                                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.95))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(Color.black.opacity(0.55), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5))
                    }

                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onExpand()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 26)
                            .background(Color.black.opacity(0.55), in: Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5))
                    }
                    .accessibilityLabel("全屏放大")

                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onClose()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 26)
                            .background(Color.black.opacity(0.55), in: Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5))
                    }
                    .accessibilityLabel("关闭小窗")
                }
                .padding(8)

                Spacer()

                HStack {
                    Spacer()
                    HStack(spacing: 4) {
                        Image(systemName: "hand.tap.fill")
                            .font(.system(size: 9))
                        Text("点按放大操控")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(Color.black.opacity(0.55), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
                    .padding(8)
                    .allowsHitTesting(false)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 206)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.22), radius: 12, y: 5)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .task {
            if !controller.isConnected && !controller.isConnecting {
                await controller.start()
            }
        }
    }
}

// MARK: - Full-Screen Studio Remote Screen View

struct RemoteScreenView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var ownedController: RemoteScreenController?
    private let sharedController: RemoteScreenController?
    @State private var showShortcutBar = true
    @State private var showVirtualKeyboard = false
    @State private var isKeyboardActive = false
    @State private var keyboardWinMode = false
    @State private var landscapeHudVisible = true

    // Video zoom & pan state
    @State private var zoomScale: CGFloat = 1.0
    @State private var baseZoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var basePanOffset: CGSize = .zero
    @State private var lastVideoDrag: CGPoint?

    // Trackpad state
    @State private var hasUsedTrackpad = false
    @State private var sensitivityLevel: Int = 1 // 0 = 精细, 1 = 标准, 2 = 快速
    @State private var isPadDragging = false
    @State private var isDragLocked = false
    @State private var autoFollowCursor = true
    @State private var videoStageSize: CGSize = .zero

    private var sensitivityMultiplier: Double {
        switch sensitivityLevel {
        case 0: return 0.72
        case 2: return 1.45
        default: return 1.0
        }
    }

    private var sensitivityLabel: String {
        switch sensitivityLevel {
        case 0: return "精细"
        case 2: return "快速"
        default: return "标准"
        }
    }

    private let studioBg = Color(red: 0.043, green: 0.047, blue: 0.055)
    private let deckSurface = Color(red: 0.082, green: 0.088, blue: 0.102)
    private let keycapSurface = Color(red: 0.125, green: 0.133, blue: 0.153)
    private let hairline = Color.white.opacity(0.11)

    private var controller: RemoteScreenController {
        sharedController ?? ownedController!
    }

    init(client: HostClient) {
        self.sharedController = nil
        _ownedController = State(initialValue: RemoteScreenController(client: client))
    }

    init(controller: RemoteScreenController) {
        self.sharedController = controller
        _ownedController = State(initialValue: nil)
    }

    var body: some View {
        GeometryReader { rootGeo in
            let isLandscape = rootGeo.size.width > rootGeo.size.height

            ZStack {
                studioBg.ignoresSafeArea()

                // Single persistent VStack + videoStage identity across portrait & landscape
                // so rotating never destroys AVSampleBufferDisplayLayer or flashes black.
                VStack(spacing: isLandscape ? 0 : 10) {
                    if !isLandscape {
                        topBar
                            .padding(.horizontal, 14)
                            .padding(.top, 6)
                    }

                    videoStage(isLandscape: isLandscape)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: isLandscape ? 0 : 12, style: .continuous))
                        .padding(.horizontal, isLandscape ? 0 : 8)
                        .ignoresSafeArea(edges: isLandscape ? .all : [])

                    if !isLandscape {
                        if controller.isConnected && !controller.accessibilityGranted {
                            accessibilityPermissionBanner
                                .padding(.horizontal, 12)
                        }

                        VStack(spacing: 10) {
                            modeAndZoomBar

                            if showVirtualKeyboard {
                                RemoteVirtualKeyboardView(
                                    isWindowsLayout: $keyboardWinMode,
                                    isCompactLandscape: false,
                                    onKey: { key, mods in
                                        controller.sendKey(key, modifiers: mods)
                                    },
                                    onText: { text in
                                        controller.sendText(text)
                                    },
                                    onSwitchToSystemIME: {
                                        showVirtualKeyboard = false
                                        isKeyboardActive = true
                                    },
                                    onDismiss: {
                                        withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) {
                                            showVirtualKeyboard = false
                                        }
                                    }
                                )
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                            } else {
                                if controller.trackpadMode {
                                    precisionTrackpadDeck
                                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                                }

                                if showShortcutBar {
                                    keycapBar
                                }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                    }
                }
                .ignoresSafeArea(.keyboard)

                // Zero-lag pre-mounted native UITextField for instant system keyboard + real-time IME streaming
                DirectRemoteKeyboardHost(
                    isActive: $isKeyboardActive,
                    onText: { text in
                        controller.sendText(text)
                    },
                    onKey: { key, mods in
                        controller.sendKey(key, modifiers: mods)
                    },
                    onSwitchToVirtualKeyboard: {
                        isKeyboardActive = false
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) {
                            showVirtualKeyboard = true
                        }
                    }
                )
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .allowsHitTesting(false)

                // Landscape immersive trackpad + floating HUD overlay (never touches videoStage identity)
                if isLandscape {
                    landscapeOverlay
                        .ignoresSafeArea(.keyboard)
                }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            if !controller.isConnected && !controller.isConnecting {
                await controller.start()
            } else {
                controller.sendJSONKeyFrameRequest()
            }
        }
        .onChange(of: controller.cursorContext.kind) { oldKind, newKind in
            if newKind == .textInput && oldKind != .textInput {
                UISelectionFeedbackGenerator().selectionChanged()
            }
        }
        .onDisappear {
            if sharedController == nil {
                controller.stop()
            }
        }
    }

    // MARK: - Landscape Immersive Overlay

    private var landscapeOverlay: some View {
        ZStack {
            // Full-screen multi-touch precision trackpad layer in landscape trackpad mode (when not zoomed)
            if controller.trackpadMode && zoomScale <= 1.05 && !isKeyboardActive && !showVirtualKeyboard {
                NativePrecisionTrackpadView(
                    sensitivity: sensitivityMultiplier,
                    onPixelMove: { dxPx, dyPx in
                        controller.sendPixelMove(dxPx: dxPx, dyPx: dyPx)
                    },
                    onTwoFingerScroll: { dx, dy in
                        controller.sendScroll(dx: dx, dy: dy)
                    },
                    onLeftClick: {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        controller.sendClick(right: false)
                    },
                    onDoubleClick: {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        controller.sendDoubleClick()
                    },
                    onRightClick: {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        controller.sendClick(right: true)
                    },
                    onDragStateChange: { active in
                        isPadDragging = active
                        if active {
                            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                            controller.sendMouseDown(right: false)
                        } else {
                            controller.sendMouseUp(right: false)
                        }
                    },
                    onThreeFingerGesture: { direction in
                        handleThreeFingerGesture(direction)
                    }
                )
                .ignoresSafeArea()
            }

            // Landscape floating HUD + Right-Side Vertical Keycap Rail (fits inside 19.5:9 side pillarbox!)
            ZStack {
                VStack(spacing: 0) {
                    if landscapeHudVisible {
                        landscapeTopCapsule
                            .padding(.top, 6)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    } else {
                        HStack {
                            Spacer()
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                    landscapeHudVisible = true
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle.fill")
                                    .font(.system(size: 20))
                                    .foregroundStyle(.white.opacity(0.55))
                                    .padding(6)
                                    .background(Color.black.opacity(0.35), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 8)
                            .padding(.trailing, 14)
                        }
                    }

                    if isPadDragging {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 7, height: 7)
                            Text("拖拽中 · 松手释放")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.accentColor.opacity(0.38), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.8), lineWidth: 0.75))
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                    }

                    Spacer()

                    if showVirtualKeyboard && !isKeyboardActive {
                        RemoteVirtualKeyboardView(
                            isWindowsLayout: $keyboardWinMode,
                            isCompactLandscape: true,
                            onKey: { key, mods in
                                controller.sendKey(key, modifiers: mods)
                            },
                            onText: { text in
                                controller.sendText(text)
                            },
                            onSwitchToSystemIME: {
                                showVirtualKeyboard = false
                                isKeyboardActive = true
                            },
                            onDismiss: {
                                withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) {
                                    showVirtualKeyboard = false
                                }
                            }
                        )
                        .padding(.horizontal, 14)
                        .padding(.bottom, 6)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else if !isKeyboardActive && !isPadDragging && !isDragLocked && controller.cursorContext.kind != .none {
                        smartContextActionPill(context: controller.cursorContext)
                            .padding(.bottom, 10)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }

                // Right-edge vertical shortcut keycap rail (zero obstruction of Mac desktop!)
                if landscapeHudVisible && showShortcutBar && !isKeyboardActive && !showVirtualKeyboard {
                    HStack {
                        Spacer()
                        landscapeSideKeycapRail
                            .padding(.trailing, 6)
                            .padding(.vertical, 10)
                    }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
    }

    private var landscapeSideKeycapRail: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 6) {
                sideKeycap("Esc") { controller.sendKey("esc") }
                sideKeycap("Tab") { controller.sendKey("tab") }
                sideKeycap("⌘C") { controller.sendKey("c", modifiers: ["cmd"]) }
                sideKeycap("⌘V") { controller.sendKey("v", modifiers: ["cmd"]) }
                sideKeycap("⌘Z") { controller.sendKey("z", modifiers: ["cmd"]) }
                sideKeycap("⌘S") { controller.sendKey("s", modifiers: ["cmd"]) }
                sideKeycap("⌘↵") { controller.sendKey("enter", modifiers: ["cmd"]) }
                sideKeycap("↵") { controller.sendKey("enter") }
                sideKeycap("⌫") { controller.sendKey("backspace") }
                sideKeycap("↑") { controller.sendKey("up") }
                sideKeycap("↓") { controller.sendKey("down") }
                sideKeycap("←") { controller.sendKey("left") }
                sideKeycap("→") { controller.sendKey("right") }
            }
            .padding(.vertical, 6)
        }
        .frame(width: 44)
    }

    private func sideKeycap(_ title: String, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: 40, height: 30)
                .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(TactileScaleButtonStyle())
    }

    /// Centered compact capsule in landscape so it never blocks macOS top-left traffic lights or top-right menu bar
    private var landscapeTopCapsule: some View {
        HStack(spacing: 7) {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                if sharedController == nil {
                    controller.stop()
                }
                dismiss()
            } label: {
                Image(systemName: sharedController != nil ? "chevron.down" : "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.1), in: Circle())
            }

            Menu {
                RemoteScreenSourceMenuItems(controller: controller)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: controller.activeSource?.isDisplay == false ? "macwindow" : "display")
                        .font(.system(size: 11))
                    Text(controller.activeSource?.displayTitle ?? "画面源")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .frame(maxWidth: 140)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(Color.white.opacity(0.08), in: Capsule())
            }

            if controller.isConnected {
                let rtt = controller.rttMs.map { "\($0)ms" } ?? "—"
                let dotColor = controller.isCloudRelay
                    ? Color(red: 1.0, green: 0.62, blue: 0.04)
                    : Color(red: 0.19, green: 0.82, blue: 0.35)
                Button {
                    controller.cycleQuality()
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                } label: {
                    HStack(spacing: 4) {
                        Circle().fill(dotColor).frame(width: 6, height: 6)
                        Text("\(controller.quality.rawValue) · \(rtt) · \(controller.fps)fps")
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.95))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .background(Color.white.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            // Quick 1x / 2x Zoom in Landscape
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                    if zoomScale > 1.1 {
                        zoomScale = 1.0
                        baseZoomScale = 1.0
                        panOffset = .zero
                        basePanOffset = .zero
                    } else {
                        zoomScale = 2.0
                        baseZoomScale = 2.0
                    }
                }
            } label: {
                Text(zoomScale > 1.1 ? "1×" : "2×")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(zoomScale > 1.1 ? Color.accentColor : Color.white.opacity(0.9))
                    .padding(.horizontal, 7)
                    .frame(height: 28)
                    .background(zoomScale > 1.1 ? Color.accentColor.opacity(0.24) : Color.white.opacity(0.08), in: Capsule())
            }
            .buttonStyle(.plain)

            // Trackpad / Direct Touch toggle
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                controller.trackpadMode.toggle()
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: controller.trackpadMode ? "rectangle.and.hand.point.up.left" : "hand.tap")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(controller.trackpadMode ? "触控板" : "直触")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(controller.trackpadMode ? Color.accentColor.opacity(0.32) : Color.white.opacity(0.08), in: Capsule())
            }
            .buttonStyle(.plain)

            // Sensitivity cycle
            if controller.trackpadMode {
                Button {
                    UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                    sensitivityLevel = (sensitivityLevel + 1) % 3
                } label: {
                    Text(sensitivityLabel)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 7)
                        .frame(height: 28)
                        .background(Color.white.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            // Virtual keyboard button (toggles full Mac/Win virtual keyboard; also dismisses system IME if open)
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                if isKeyboardActive {
                    isKeyboardActive = false
                } else {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) {
                        showVirtualKeyboard.toggle()
                    }
                }
            } label: {
                let active = showVirtualKeyboard || isKeyboardActive
                Image(systemName: active ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(active ? Color.accentColor : Color.white)
                    .frame(width: 28, height: 28)
                    .background(active ? Color.accentColor.opacity(0.22) : Color.white.opacity(0.1), in: Circle())
            }

            // Hide HUD for 100% immersive view
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(.easeInOut(duration: 0.2)) {
                    landscapeHudVisible = false
                }
            } label: {
                Image(systemName: "eye.slash")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .accessibilityLabel("隐藏悬浮栏")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.72), in: Capsule())
        .overlay(Capsule().strokeBorder(hairline, lineWidth: 0.6))
    }

    // MARK: - Interactive Video Stage (Pinch-to-Zoom + Pan + Direct Touch)

    private func videoStage(isLandscape: Bool) -> some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                RemoteVideoSurface(controller: controller)
                    .scaleEffect(zoomScale)
                    .offset(panOffset)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .onAppear { videoStageSize = geo.size }
                    .onChange(of: geo.size) { _, newSize in videoStageSize = newSize }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 2)
                            .onChanged { value in
                                if zoomScale > 1.05 {
                                    let maxX = geo.size.width * (zoomScale - 1) * 0.5
                                    let maxY = geo.size.height * (zoomScale - 1) * 0.5
                                    panOffset = CGSize(
                                        width: min(maxX, max(-maxX, basePanOffset.width + value.translation.width)),
                                        height: min(maxY, max(-maxY, basePanOffset.height + value.translation.height))
                                    )
                                } else if controller.trackpadMode {
                                    if let prev = lastVideoDrag {
                                        let dx = (value.location.x - prev.x) / max(1, geo.size.width) * 1.4
                                        let dy = (value.location.y - prev.y) / max(1, geo.size.height) * 1.4
                                        controller.sendRelativeMove(dx: dx, dy: dy)
                                    }
                                    lastVideoDrag = value.location
                                } else {
                                    let nx = min(1, max(0, value.location.x / max(1, geo.size.width)))
                                    let ny = min(1, max(0, value.location.y / max(1, geo.size.height)))
                                    controller.sendAbsoluteMove(x: nx, y: ny)
                                }
                            }
                            .onEnded { _ in
                                lastVideoDrag = nil
                                basePanOffset = panOffset
                            }
                    )
                    .simultaneousGesture(
                        MagnificationGesture()
                            .onChanged { value in
                                let next = min(3.5, max(1.0, baseZoomScale * value))
                                zoomScale = next
                                if next <= 1.02 {
                                    panOffset = .zero
                                    basePanOffset = .zero
                                }
                            }
                            .onEnded { _ in
                                baseZoomScale = zoomScale
                                if zoomScale <= 1.05 {
                                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                        zoomScale = 1.0
                                        baseZoomScale = 1.0
                                        panOffset = .zero
                                        basePanOffset = .zero
                                    }
                                }
                            }
                    )
                    .onTapGesture(count: 2) { location in
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        if controller.trackpadMode {
                            controller.sendDoubleClick()
                        } else {
                            let nx = min(1, max(0, location.x / max(1, geo.size.width)))
                            let ny = min(1, max(0, location.y / max(1, geo.size.height)))
                            controller.sendDoubleClick(x: nx, y: ny)
                        }
                    }
                    .onTapGesture(count: 1) { location in
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        if controller.trackpadMode {
                            controller.sendClick()
                        } else {
                            let nx = min(1, max(0, location.x / max(1, geo.size.width)))
                            let ny = min(1, max(0, location.y / max(1, geo.size.height)))
                            controller.sendClick(x: nx, y: ny)
                        }
                    }

                // Floating Zoom Reset Pill (only when zoomed in)
                if zoomScale > 1.05 {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                    zoomScale = 1.0
                                    baseZoomScale = 1.0
                                    panOffset = .zero
                                    basePanOffset = .zero
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(String(format: "%.1f×", zoomScale))
                                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                                    Text("还原")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.8))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.black.opacity(0.68), in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
                            }
                            .buttonStyle(.plain)
                            .padding(10)
                        }
                    }
                }

                // Connecting / Error overlays
                if controller.isConnecting {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text("正在连接远程画面…")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(hairline, lineWidth: 0.5))
                } else if controller.needsScreenPermission {
                    permissionChecklistCard
                } else if let error = controller.errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title2)
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                        Button("重试") {
                            Task { await controller.start() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(18)
                    .frame(maxWidth: 280)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(hairline, lineWidth: 0.5)
                    )
                }
            }
        }
    }

    // MARK: - First-Use Permission Checklist & Accessibility Banner

    private var permissionChecklistCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("首次使用需在电脑端授权")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("权限均由电脑端 Dimo 向系统请求")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.65))
                }
            }

            VStack(spacing: 8) {
                permissionChecklistRow(
                    title: "屏幕录制",
                    subtitle: "用于实时查看电脑画面（必选）",
                    granted: controller.screenRecordingGranted
                )
                permissionChecklistRow(
                    title: "辅助功能",
                    subtitle: "用于远程触控板鼠键操控（推荐）",
                    granted: controller.accessibilityGranted
                )
            }
            .padding(10)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            HStack(spacing: 8) {
                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    Task { await controller.requestHostPermissions("all") }
                } label: {
                    HStack(spacing: 6) {
                        if controller.requestingPermissions {
                            ProgressView().controlSize(.mini).tint(.white)
                        }
                        Text("在电脑上请求授权")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .foregroundStyle(.white)
                }
                .buttonStyle(TactileScaleButtonStyle())
                .disabled(controller.requestingPermissions)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    Task { await controller.start() }
                } label: {
                    Text("重新检测")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(TactileScaleButtonStyle())
            }
        }
        .padding(16)
        .frame(maxWidth: 320)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(hairline, lineWidth: 0.6)
        )
    }

    private func permissionChecklistRow(title: String, subtitle: String, granted: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(granted ? Color(red: 0.19, green: 0.82, blue: 0.35) : Color(red: 1.0, green: 0.62, blue: 0.04))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.65))
            }
            Spacer(minLength: 4)
            Text(granted ? "已授权" : "未授权")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(granted ? Color(red: 0.19, green: 0.82, blue: 0.35) : Color(red: 1.0, green: 0.62, blue: 0.04))
        }
    }

    private var accessibilityPermissionBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color(red: 1.0, green: 0.62, blue: 0.04))
            Text("仅可观看 · 点此在电脑端开启「辅助功能」以启用操控")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                Task { await controller.refreshSources() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .background(Color(red: 1.0, green: 0.62, blue: 0.04).opacity(0.18), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color(red: 1.0, green: 0.62, blue: 0.04).opacity(0.45), lineWidth: 0.6)
        )
        .onTapGesture {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            Task { await controller.requestHostPermissions("accessibility") }
        }
    }

    // MARK: - Top Studio Bar (Frameless, Calm & Clean)

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                if sharedController == nil {
                    controller.stop()
                }
                dismiss()
            } label: {
                Image(systemName: sharedController != nil ? "chevron.down" : "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(TactileScaleButtonStyle())
            .accessibilityLabel(sharedController != nil ? "收起回小窗" : "关闭")

            Menu {
                RemoteScreenSourceMenuItems(controller: controller)
            } label: {
                HStack(spacing: 5) {
                    Text(controller.activeSource?.displayTitle ?? "选择画面源")
                        .font(.system(size: 14.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.45))
                }
                .foregroundStyle(.white.opacity(0.95))
                .frame(height: 32)
                .contentShape(Rectangle())
            }
            .layoutPriority(0)

            Spacer(minLength: 6)

            if controller.isConnected {
                let rtt = controller.rttMs.map { "\($0)ms" } ?? "—"
                let dotColor = controller.isCloudRelay
                    ? Color(red: 1.0, green: 0.62, blue: 0.04)
                    : Color(red: 0.19, green: 0.82, blue: 0.35)
                Button {
                    controller.cycleQuality()
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 6, height: 6)
                        Text("\(controller.quality.rawValue) · \(rtt)")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.68))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 30)
                    .background(Color.white.opacity(0.06), in: Capsule())
                }
                .buttonStyle(TactileScaleButtonStyle())
                .layoutPriority(1)
            }

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                if isKeyboardActive {
                    isKeyboardActive = false
                } else {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) {
                        showVirtualKeyboard.toggle()
                    }
                }
            } label: {
                let active = showVirtualKeyboard || isKeyboardActive
                Image(systemName: active ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundStyle(active ? Color.accentColor : Color.white.opacity(0.85))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(TactileScaleButtonStyle())
            .accessibilityLabel("虚拟键盘")
        }
    }

    // MARK: - Mode Switch & Quick Controls (Frameless Minimal Strip)

    private var modeAndZoomBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                modeSegmentButton(title: "触控板", active: controller.trackpadMode) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        controller.trackpadMode = true
                    }
                }
                modeSegmentButton(title: "直触", active: !controller.trackpadMode) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        controller.trackpadMode = false
                    }
                }
            }
            .padding(2)
            .background(Color.white.opacity(0.055), in: Capsule())

            Spacer()

            if controller.trackpadMode {
                Button {
                    UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                    sensitivityLevel = (sensitivityLevel + 1) % 3
                } label: {
                    Text(sensitivityLabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.62))
                        .padding(.horizontal, 8)
                        .frame(height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TactileScaleButtonStyle())
            }

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                    if zoomScale > 1.1 {
                        zoomScale = 1.0
                        baseZoomScale = 1.0
                        panOffset = .zero
                        basePanOffset = .zero
                    } else {
                        zoomScale = 2.0
                        baseZoomScale = 2.0
                    }
                }
            } label: {
                Text(zoomScale > 1.1 ? "1×" : "2×")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(zoomScale > 1.1 ? Color.accentColor : Color.white.opacity(0.62))
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(TactileScaleButtonStyle())

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(.easeInOut(duration: 0.18)) {
                    showShortcutBar.toggle()
                }
            } label: {
                Image(systemName: showShortcutBar ? "chevron.down" : "command")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(TactileScaleButtonStyle())
        }
    }

    private func modeSegmentButton(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Text(title)
                .font(.system(size: 12, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? Color.white : Color.white.opacity(0.48))
                .padding(.horizontal, 12)
                .frame(height: 26)
                .background(active ? Color.white.opacity(0.13) : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Precision Tactile Trackpad Deck (Momentum Scroll + Edge Glide + Charge Ring + 3-Finger Gestures)

    private func handleThreeFingerGesture(_ direction: ThreeFingerDirection) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        switch direction {
        case .up:
            controller.sendKey("up", modifiers: ["ctrl"])
        case .right:
            controller.sendKey("[", modifiers: ["cmd"])
        case .left:
            controller.sendKey("]", modifiers: ["cmd"])
        }
    }

    private var precisionTrackpadDeck: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                // Native multi-touch precision trackpad surface
                ZStack {
                    NativePrecisionTrackpadView(
                        sensitivity: sensitivityMultiplier,
                        onPixelMove: { dxPx, dyPx in
                            if !hasUsedTrackpad {
                                withAnimation(.easeOut(duration: 0.25)) { hasUsedTrackpad = true }
                            }
                            controller.sendPixelMove(dxPx: dxPx, dyPx: dyPx)
                            if autoFollowCursor && zoomScale > 1.05 && videoStageSize.width > 1 {
                                let srcW = Double(controller.activeSource?.width ?? 1512)
                                let srcH = Double(controller.activeSource?.height ?? 982)
                                let maxX = videoStageSize.width * (zoomScale - 1) * 0.5
                                let maxY = videoStageSize.height * (zoomScale - 1) * 0.5
                                let shiftX = -(dxPx / max(1, srcW)) * Double(videoStageSize.width) * Double(zoomScale) * 0.65
                                let shiftY = -(dyPx / max(1, srcH)) * Double(videoStageSize.height) * Double(zoomScale) * 0.65
                                let nextW = min(maxX, max(-maxX, panOffset.width + shiftX))
                                let nextH = min(maxY, max(-maxY, panOffset.height + shiftY))
                                panOffset = CGSize(width: nextW, height: nextH)
                                basePanOffset = panOffset
                            }
                        },
                        onTwoFingerScroll: { dx, dy in
                            if !hasUsedTrackpad {
                                withAnimation(.easeOut(duration: 0.25)) { hasUsedTrackpad = true }
                            }
                            controller.sendScroll(dx: dx, dy: dy)
                        },
                        onLeftClick: {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            if isDragLocked {
                                isDragLocked = false
                                controller.sendMouseUp(right: false)
                            } else {
                                controller.sendClick(right: false)
                            }
                        },
                        onDoubleClick: {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            controller.sendDoubleClick()
                        },
                        onRightClick: {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            controller.sendClick(right: true)
                        },
                        onDragStateChange: { active in
                            isPadDragging = active
                            if active {
                                UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                                controller.sendMouseDown(right: false)
                            } else {
                                controller.sendMouseUp(right: false)
                            }
                        },
                        onThreeFingerGesture: { direction in
                            handleThreeFingerGesture(direction)
                        }
                    )

                    if isPadDragging || isDragLocked {
                        VStack {
                            HStack {
                                Button {
                                    if isDragLocked {
                                        isDragLocked = false
                                        controller.sendMouseUp(right: false)
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    }
                                } label: {
                                    HStack(spacing: 5) {
                                        Circle()
                                            .fill(Color.accentColor)
                                            .frame(width: 6.5, height: 6.5)
                                        Text(isDragLocked ? "拖拽锁定中 · 点此释放" : "拖拽中 · 贴边可续滑")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(.white)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Color.accentColor.opacity(0.32), in: Capsule())
                                    .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 0.6))
                                }
                                .buttonStyle(.plain)
                                .padding(9)
                                Spacer()
                            }
                            Spacer()
                        }
                    } else if controller.cursorContext.kind != .none {
                        VStack {
                            smartContextActionPill(context: controller.cursorContext)
                                .padding(.top, 9)
                                .padding(.horizontal, 10)
                                .transition(.move(edge: .top).combined(with: .opacity))
                            Spacer()
                        }
                    } else if !hasUsedTrackpad {
                        Text("轻点左键 · 长按拖拽 · 双指惯性滚动 · 三指切屏")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.24))
                            .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(.spring(response: 0.25, dampingFraction: 0.86), value: controller.cursorContext)

                // Seamless Right-Edge Momentum Scroll Rail (dim at rest, gently brightens when scrolling)
                NativeMomentumScrollRailView { dy in
                    if !hasUsedTrackpad {
                        withAnimation(.easeOut(duration: 0.25)) { hasUsedTrackpad = true }
                    }
                    controller.sendScroll(dx: 0, dy: dy)
                }
                .frame(width: 26)
            }
            .frame(height: 198)
        }
        .background(
            LinearGradient(
                colors: [Color.white.opacity(0.072), Color.white.opacity(0.042)],
                startPoint: .top,
                endPoint: .bottom
            ),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder((isPadDragging || isDragLocked) ? Color.accentColor.opacity(0.85) : Color.clear, lineWidth: 1.4)
        )
        .animation(.easeOut(duration: 0.15), value: isPadDragging || isDragLocked)
    }

    // MARK: - Smart Context-Aware Floating Pill

    @ViewBuilder
    private func smartContextActionPill(context: RemoteCursorContext) -> some View {
        HStack(spacing: 6) {
            switch context.kind {
            case .textInput:
                contextPillChip(
                    icon: context.isPassword ? "lock.fill" : "keyboard",
                    title: context.isPassword ? "密码输入" : "输入文字",
                    accent: true
                ) {
                    controller.sendClick(right: false)
                    isKeyboardActive = true
                }
                contextPillChip(icon: "doc.on.clipboard", title: "粘贴") {
                    controller.sendClick(right: false)
                    controller.sendKey("v", modifiers: ["cmd"])
                }
                contextPillChip(icon: "selection.pin.in.out", title: "全选") {
                    controller.sendClick(right: false)
                    controller.sendKey("a", modifiers: ["cmd"])
                }

            case .textSelect:
                contextPillChip(icon: "text.cursor", title: "划词选择", accent: true) {
                    isDragLocked = true
                    UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                    controller.sendMouseDown(right: false)
                }
                contextPillChip(icon: "doc.on.doc", title: "复制") {
                    controller.sendKey("c", modifiers: ["cmd"])
                }
                contextPillChip(icon: "selection.pin.in.out", title: "全选") {
                    controller.sendClick(right: false)
                    controller.sendKey("a", modifiers: ["cmd"])
                }

            case .file:
                contextPillChip(icon: "arrow.up.right.square", title: "打开", accent: true) {
                    controller.sendDoubleClick()
                }
                contextPillChip(icon: "hand.draw", title: "拖拽") {
                    isDragLocked = true
                    UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                    controller.sendMouseDown(right: false)
                }
                contextPillChip(icon: "ellipsis.circle", title: "右键") {
                    controller.sendClick(right: true)
                }

            case .button:
                contextPillChip(
                    icon: "hand.tap",
                    title: context.label.isEmpty ? "点击" : "点击 · \(context.label)",
                    accent: true
                ) {
                    controller.sendClick(right: false)
                }

            case .titleBar:
                contextPillChip(icon: "arrow.up.and.down.and.arrow.left.and.right", title: "拖动窗口", accent: true) {
                    isDragLocked = true
                    UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                    controller.sendMouseDown(right: false)
                }

            case .none:
                EmptyView()
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.62), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6))
    }

    private func contextPillChip(icon: String, title: String, accent: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(accent ? Color.white : Color.white.opacity(0.9))
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(accent ? Color.accentColor.opacity(0.85) : Color.white.opacity(0.12), in: Capsule())
        }
        .buttonStyle(TactileScaleButtonStyle())
    }

    // MARK: - Frameless Floating Keycaps (No Outer Tray Box!)

    private var keycapBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                keycap("Esc") { controller.sendKey("esc") }
                keycap("Tab") { controller.sendKey("tab") }
                keycap("⌘C") { controller.sendKey("c", modifiers: ["cmd"]) }
                keycap("⌘V") { controller.sendKey("v", modifiers: ["cmd"]) }
                keycap("⌘Z") { controller.sendKey("z", modifiers: ["cmd"]) }
                keycap("⌘S") { controller.sendKey("s", modifiers: ["cmd"]) }
                keycap("⌘↵") { controller.sendKey("enter", modifiers: ["cmd"]) }
                keycap("↵") { controller.sendKey("enter") }
                keycap("⌫") { controller.sendKey("backspace") }
                keycap("↑") { controller.sendKey("up") }
                keycap("↓") { controller.sendKey("down") }
                keycap("←") { controller.sendKey("left") }
                keycap("→") { controller.sendKey("right") }
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 2)
        }
    }

    private func keycap(_ title: String, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.86))
                .frame(minWidth: 38, minHeight: 32)
                .padding(.horizontal, 7)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(TactileScaleButtonStyle())
    }
}

private struct TactileScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .brightness(configuration.isPressed ? 0.14 : 0.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

private struct TactilePaddleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Color.white.opacity(0.10) : Color.clear)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

// MARK: - Native Multi-Touch Precision Trackpad (Momentum Scroll + Edge Glide + Charge Ring + Tap Ripples + 3-Finger)

private enum ThreeFingerDirection {
    case up
    case left
    case right
}

private struct NativePrecisionTrackpadView: UIViewRepresentable {
    let sensitivity: Double
    let onPixelMove: (Double, Double) -> Void
    let onTwoFingerScroll: (Double, Double) -> Void
    let onLeftClick: () -> Void
    let onDoubleClick: () -> Void
    let onRightClick: () -> Void
    let onDragStateChange: (Bool) -> Void
    let onThreeFingerGesture: (ThreeFingerDirection) -> Void

    func makeUIView(context: Context) -> PrecisionTrackpadUIView {
        let view = PrecisionTrackpadUIView()
        updateCallbacks(view)
        return view
    }

    func updateUIView(_ uiView: PrecisionTrackpadUIView, context: Context) {
        updateCallbacks(uiView)
    }

    private func updateCallbacks(_ view: PrecisionTrackpadUIView) {
        view.sensitivity = sensitivity
        view.onPixelMove = onPixelMove
        view.onTwoFingerScroll = onTwoFingerScroll
        view.onLeftClick = onLeftClick
        view.onDoubleClick = onDoubleClick
        view.onRightClick = onRightClick
        view.onDragStateChange = onDragStateChange
        view.onThreeFingerGesture = onThreeFingerGesture
    }
}

private final class PrecisionTrackpadUIView: UIView {
    private enum GestureMode {
        case idle
        case single
        case twoFingerScroll
        case threeFinger
    }

    var sensitivity: Double = 1.0
    var onPixelMove: ((Double, Double) -> Void)?
    var onTwoFingerScroll: ((Double, Double) -> Void)?
    var onLeftClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var onRightClick: (() -> Void)?
    var onDragStateChange: ((Bool) -> Void)?
    var onThreeFingerGesture: ((ThreeFingerDirection) -> Void)?

    private var activeTouches: Set<UITouch> = []
    private var gestureMode: GestureMode = .idle
    private var gestureStartTime: TimeInterval = 0
    private var gestureStartPoint: CGPoint = .zero
    private var maxDisplacement: CGFloat = 0
    private var maxTouchCount: Int = 0
    private var deadzoneBroken = false
    private var lastCentroid: CGPoint?
    private var lastMoveTime: TimeInterval = 0

    // Tap-and-a-half & Long-press drag state
    private var lastSingleTapTime: TimeInterval = 0
    private var armedForDoubleOrDrag = false
    private var isDragging = false
    private var chargeStartWorkItem: DispatchWorkItem?
    private var longPressWorkItem: DispatchWorkItem?

    // Three-finger swipe state
    private var threeFingerStartPoint: CGPoint?
    private var threeFingerTriggered = false

    // Momentum scroll & drag edge-glide CADisplayLink
    private var displayLink: CADisplayLink?
    private var scrollVelX: Double = 0
    private var scrollVelY: Double = 0
    private var isMomentumScrolling = false
    private var lastScrollSampleTime: TimeInterval = 0

    // Sub-pixel remainder & 8ms coalescing
    private var pendingDx: Double = 0
    private var pendingDy: Double = 0
    private var lastFlushTime: TimeInterval = 0

    // Tactile touch glow ring layer
    private let touchGlowLayer: CAShapeLayer = {
        let layer = CAShapeLayer()
        layer.path = UIBezierPath(ovalIn: CGRect(x: -20, y: -20, width: 40, height: 40)).cgPath
        layer.fillColor = UIColor.white.withAlphaComponent(0.06).cgColor
        layer.strokeColor = UIColor.white.withAlphaComponent(0.18).cgColor
        layer.lineWidth = 1.0
        layer.opacity = 0
        return layer
    }()

    // Long-press drag charge progress ring (animates 110ms -> 350ms)
    private let chargeRingLayer: CAShapeLayer = {
        let layer = CAShapeLayer()
        let path = UIBezierPath(
            arcCenter: .zero,
            radius: 25,
            startAngle: -.pi / 2,
            endAngle: 1.5 * .pi,
            clockwise: true
        )
        layer.path = path.cgPath
        layer.fillColor = UIColor.clear.cgColor
        layer.strokeColor = UIColor.systemBlue.withAlphaComponent(0.92).cgColor
        layer.lineWidth = 2.2
        layer.lineCap = .round
        layer.strokeStart = 0
        layer.strokeEnd = 0
        layer.opacity = 0
        return layer
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        isExclusiveTouch = true
        layer.addSublayer(touchGlowLayer)
        layer.addSublayer(chargeRingLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        stopDisplayLink()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            stopDisplayLink()
            cancelLongPress()
        }
    }

    // MARK: - DisplayLink (Momentum Scroll & Drag Edge-Glide)

    private func ensureDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        isMomentumScrolling = false
        scrollVelX = 0
        scrollVelY = 0
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        let dt = max(0.004, min(0.033, link.targetTimestamp - link.timestamp))

        if isMomentumScrolling {
            let decay = pow(0.92, dt * 60.0)
            scrollVelX *= decay
            scrollVelY *= decay
            let stepX = scrollVelX * dt
            let stepY = scrollVelY * dt
            if hypot(scrollVelX, scrollVelY) < 28.0 {
                isMomentumScrolling = false
                scrollVelX = 0
                scrollVelY = 0
            } else if abs(stepX) >= 0.4 || abs(stepY) >= 0.4 {
                onTwoFingerScroll?(stepX, stepY)
            }
        }

        if isDragging, let pt = lastCentroid, bounds.width > 40, bounds.height > 40 {
            let margin: CGFloat = 20
            var gx: Double = 0
            var gy: Double = 0
            if pt.x < margin {
                gx = -Double((margin - pt.x) / margin)
            } else if pt.x > bounds.width - margin {
                gx = Double((pt.x - (bounds.width - margin)) / margin)
            }
            if pt.y < margin {
                gy = -Double((margin - pt.y) / margin)
            } else if pt.y > bounds.height - margin {
                gy = Double((pt.y - (bounds.height - margin)) / margin)
            }
            if gx != 0 || gy != 0 {
                let speed = 520.0 * sensitivity * dt
                pendingDx += gx * speed
                pendingDy += gy * speed
                flushPendingMove(now: CACurrentMediaTime(), force: true)
            }
        }

        if !isMomentumScrolling && !isDragging {
            stopDisplayLink()
        }
    }

    // MARK: - Charge Ring & Tap Ripple Feedback

    private func cancelLongPress() {
        chargeStartWorkItem?.cancel()
        chargeStartWorkItem = nil
        longPressWorkItem?.cancel()
        longPressWorkItem = nil
        chargeRingLayer.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chargeRingLayer.opacity = 0
        chargeRingLayer.strokeEnd = 0
        CATransaction.commit()
    }

    private func scheduleLongPressDrag() {
        cancelLongPress()

        let startCharge = DispatchWorkItem { [weak self] in
            guard let self,
                  self.gestureMode == .single,
                  self.activeTouches.count == 1,
                  !self.isDragging,
                  self.maxDisplacement < 9.0,
                  let pt = self.lastCentroid
            else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.chargeRingLayer.position = pt
            self.chargeRingLayer.opacity = 1
            self.chargeRingLayer.strokeEnd = 0
            CATransaction.commit()

            let anim = CABasicAnimation(keyPath: "strokeEnd")
            anim.fromValue = 0.0
            anim.toValue = 1.0
            anim.duration = 0.24
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            anim.fillMode = .forwards
            anim.isRemovedOnCompletion = false
            self.chargeRingLayer.add(anim, forKey: "charge")
        }
        chargeStartWorkItem = startCharge
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11, execute: startCharge)

        let triggerDrag = DispatchWorkItem { [weak self] in
            guard let self,
                  self.gestureMode == .single,
                  self.activeTouches.count == 1,
                  !self.isDragging,
                  self.maxDisplacement < 9.0
            else { return }
            self.cancelLongPress()
            self.isDragging = true
            self.armedForDoubleOrDrag = false
            self.deadzoneBroken = true
            self.updateGlow(at: self.lastCentroid, dragging: true)
            self.ensureDisplayLink()
            self.onDragStateChange?(true)
        }
        longPressWorkItem = triggerDrag
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: triggerDrag)
    }

    private func emitTapRipple(at point: CGPoint, rightClick: Bool) {
        let ripple = CAShapeLayer()
        ripple.path = UIBezierPath(ovalIn: CGRect(x: -14, y: -14, width: 28, height: 28)).cgPath
        ripple.position = point
        ripple.fillColor = (rightClick ? UIColor.systemBlue : UIColor.white).withAlphaComponent(rightClick ? 0.18 : 0.10).cgColor
        ripple.strokeColor = (rightClick ? UIColor.systemBlue : UIColor.white).withAlphaComponent(rightClick ? 0.65 : 0.35).cgColor
        ripple.lineWidth = rightClick ? 1.5 : 1.0
        layer.addSublayer(ripple)

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.6
        scale.toValue = rightClick ? 2.1 : 1.75

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.26
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards
        ripple.add(group, forKey: "ripple")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
            ripple.removeFromSuperlayer()
        }
    }

    private func updateGlow(at point: CGPoint?, dragging: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let point {
            touchGlowLayer.position = point
            chargeRingLayer.position = point
            touchGlowLayer.opacity = 1
            if dragging {
                touchGlowLayer.fillColor = UIColor.systemBlue.withAlphaComponent(0.24).cgColor
                touchGlowLayer.strokeColor = UIColor.systemBlue.withAlphaComponent(0.85).cgColor
                touchGlowLayer.transform = CATransform3DMakeScale(1.2, 1.2, 1)
            } else {
                touchGlowLayer.fillColor = UIColor.white.withAlphaComponent(0.06).cgColor
                touchGlowLayer.strokeColor = UIColor.white.withAlphaComponent(0.18).cgColor
                touchGlowLayer.transform = CATransform3DIdentity
            }
        } else {
            touchGlowLayer.opacity = 0
            touchGlowLayer.transform = CATransform3DIdentity
        }
        CATransaction.commit()
    }

    private func centroid(of touches: Set<UITouch>) -> CGPoint {
        guard !touches.isEmpty else { return .zero }
        var sumX: CGFloat = 0
        var sumY: CGFloat = 0
        for t in touches {
            let p = t.location(in: self)
            sumX += p.x
            sumY += p.y
        }
        let n = CGFloat(touches.count)
        return CGPoint(x: sumX / n, y: sumY / n)
    }

    /// Non-linear pointer ballistics: micro-precision at low velocity, full-screen flick at high velocity.
    private func applyBallistics(dx: CGFloat, dy: CGFloat, dt: TimeInterval) -> (Double, Double) {
        let clampedDt = max(0.004, min(0.08, dt))
        let dist = hypot(Double(dx), Double(dy))
        let speed = dist / clampedDt // pt/s

        let gain: Double
        if speed < 110 {
            gain = 0.48
        } else if speed <= 480 {
            let t = (speed - 110) / 370.0
            gain = 0.48 + (2.35 - 0.48) * (t * t * (3 - 2 * t))
        } else {
            gain = min(3.4, 2.35 + (speed - 480) / 550.0)
        }

        let scale = gain * sensitivity * 1.35
        return (Double(dx) * scale, Double(dy) * scale)
    }

    private func flushPendingMove(now: TimeInterval, force: Bool = false) {
        guard force || (now - lastFlushTime) >= 0.008 else { return }
        let sendX = pendingDx.rounded(.towardZero)
        let sendY = pendingDy.rounded(.towardZero)
        if sendX != 0 || sendY != 0 {
            pendingDx -= sendX
            pendingDy -= sendY
            lastFlushTime = now
            onPixelMove?(sendX, sendY)
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let now = CACurrentMediaTime()
        let wasEmpty = activeTouches.isEmpty

        // Instant brake on any ongoing momentum scroll
        if isMomentumScrolling {
            isMomentumScrolling = false
            scrollVelX = 0
            scrollVelY = 0
            if !isDragging {
                stopDisplayLink()
            }
        }

        activeTouches.formUnion(touches)
        maxTouchCount = max(maxTouchCount, activeTouches.count)

        let c = centroid(of: activeTouches)
        if wasEmpty {
            gestureStartTime = now
            gestureStartPoint = c
            maxDisplacement = 0
            deadzoneBroken = false
            pendingDx = 0
            pendingDy = 0
            lastFlushTime = now
            threeFingerStartPoint = nil
            threeFingerTriggered = false
            scrollVelX = 0
            scrollVelY = 0

            if activeTouches.count == 1 {
                gestureMode = .single
                armedForDoubleOrDrag = (now - lastSingleTapTime) < 0.28
                scheduleLongPressDrag()
            } else if activeTouches.count == 2 {
                gestureMode = .twoFingerScroll
                armedForDoubleOrDrag = false
                cancelLongPress()
            } else {
                gestureMode = .threeFinger
                threeFingerStartPoint = c
                armedForDoubleOrDrag = false
                cancelLongPress()
            }
        } else {
            if activeTouches.count >= 3 && !isDragging {
                gestureMode = .threeFinger
                threeFingerStartPoint = c
                threeFingerTriggered = false
                armedForDoubleOrDrag = false
                cancelLongPress()
            } else if activeTouches.count == 2 && gestureMode == .single && !isDragging {
                gestureMode = .twoFingerScroll
                armedForDoubleOrDrag = false
                cancelLongPress()
            }
        }

        lastCentroid = c
        lastMoveTime = now
        updateGlow(at: c, dragging: isDragging)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let now = CACurrentMediaTime()
        let current = centroid(of: activeTouches)
        defer {
            lastCentroid = current
            lastMoveTime = now
        }
        guard let prev = lastCentroid else { return }
        updateGlow(at: current, dragging: isDragging)

        let dx = current.x - prev.x
        let dy = current.y - prev.y
        let dt = max(0.004, min(0.08, now - lastMoveTime))
        let dispFromStart = hypot(current.x - gestureStartPoint.x, current.y - gestureStartPoint.y)
        maxDisplacement = max(maxDisplacement, dispFromStart)

        // 3-Finger Gestures (Mission Control / Browser Back & Forward)
        if gestureMode == .threeFinger {
            cancelLongPress()
            if !threeFingerTriggered, let origin = threeFingerStartPoint, activeTouches.count >= 3 {
                let totalDx = current.x - origin.x
                let totalDy = current.y - origin.y
                if totalDy < -42 && abs(totalDy) > abs(totalDx) * 1.2 {
                    threeFingerTriggered = true
                    onThreeFingerGesture?(.up)
                } else if totalDx > 48 && abs(totalDx) > abs(totalDy) * 1.2 {
                    threeFingerTriggered = true
                    onThreeFingerGesture?(.right)
                } else if totalDx < -48 && abs(totalDx) > abs(totalDy) * 1.2 {
                    threeFingerTriggered = true
                    onThreeFingerGesture?(.left)
                }
            }
            return
        }

        // Locked 2-Finger Scroll Mode (never leaks into pointer movement when one finger lifts early!)
        if gestureMode == .twoFingerScroll {
            cancelLongPress()
            guard activeTouches.count >= 2 else { return }
            let stepDist = hypot(dx, dy)
            if stepDist > 0.25 {
                let scrollX = Double(dx) * 2.25
                let scrollY = Double(dy) * 2.25
                onTwoFingerScroll?(scrollX, scrollY)
                // Exponential smoothing for natural momentum launch velocity
                let instVx = scrollX / dt
                let instVy = scrollY / dt
                scrollVelX = scrollVelX * 0.45 + instVx * 0.55
                scrollVelY = scrollVelY * 0.45 + instVy * 0.55
                lastScrollSampleTime = now
            }
            return
        }

        // Single-finger mode
        if maxDisplacement >= 9.0 && !isDragging {
            cancelLongPress()
        }

        // Tap-and-a-half drag
        if armedForDoubleOrDrag && !isDragging && maxDisplacement > 4.5 {
            cancelLongPress()
            isDragging = true
            armedForDoubleOrDrag = false
            deadzoneBroken = true
            updateGlow(at: current, dragging: true)
            ensureDisplayLink()
            onDragStateChange?(true)
        }

        // Micro-jitter deadzone (2.5pt) prevents thumb-roll cursor drift on taps
        if !deadzoneBroken {
            if dispFromStart < 2.5 {
                return
            }
            deadzoneBroken = true
        }

        let (px, py) = applyBallistics(dx: dx, dy: dy, dt: dt)
        pendingDx += px
        pendingDy += py
        flushPendingMove(now: now)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let now = CACurrentMediaTime()
        cancelLongPress()
        flushPendingMove(now: now, force: true)
        let releasePoint = lastCentroid ?? gestureStartPoint
        activeTouches.subtract(touches)

        if !activeTouches.isEmpty {
            // If we were 2-finger scrolling and one finger lifted, keep gestureMode locked as .twoFingerScroll
            // so the remaining finger never causes spurious cursor jump.
            lastCentroid = centroid(of: activeTouches)
            lastMoveTime = now
            return
        }

        let duration = now - gestureStartTime
        if isDragging {
            isDragging = false
            onDragStateChange?(false)
            if !isMomentumScrolling { stopDisplayLink() }
        } else if gestureMode == .twoFingerScroll {
            if maxTouchCount == 2 && maxDisplacement < 12 && duration < 0.28 {
                lastSingleTapTime = 0
                emitTapRipple(at: releasePoint, rightClick: true)
                onRightClick?()
            } else if (now - lastScrollSampleTime) < 0.09 && hypot(scrollVelX, scrollVelY) > 120 {
                // Launch smooth natural momentum scroll
                isMomentumScrolling = true
                ensureDisplayLink()
            }
        } else if gestureMode == .single && maxTouchCount == 1 && maxDisplacement < 10 && duration < 0.25 {
            emitTapRipple(at: releasePoint, rightClick: false)
            if armedForDoubleOrDrag {
                lastSingleTapTime = 0
                onDoubleClick?()
            } else {
                lastSingleTapTime = now
                onLeftClick?()
            }
        }

        gestureMode = .idle
        armedForDoubleOrDrag = false
        deadzoneBroken = false
        maxTouchCount = 0
        lastCentroid = nil
        threeFingerStartPoint = nil
        threeFingerTriggered = false
        updateGlow(at: nil, dragging: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        cancelLongPress()
        activeTouches.subtract(touches)
        if activeTouches.isEmpty {
            if isDragging {
                isDragging = false
                onDragStateChange?(false)
            }
            stopDisplayLink()
            gestureMode = .idle
            armedForDoubleOrDrag = false
            deadzoneBroken = false
            maxTouchCount = 0
            lastCentroid = nil
            threeFingerStartPoint = nil
            threeFingerTriggered = false
            updateGlow(at: nil, dragging: false)
        }
    }
}

// MARK: - Right-Edge Momentum Scroll Rail (Breathing Pill + Natural Inertia)

private struct NativeMomentumScrollRailView: UIViewRepresentable {
    let onScroll: (Double) -> Void

    func makeUIView(context: Context) -> MomentumScrollRailUIView {
        let view = MomentumScrollRailUIView()
        view.onScroll = onScroll
        return view
    }

    func updateUIView(_ uiView: MomentumScrollRailUIView, context: Context) {
        uiView.onScroll = onScroll
    }
}

private final class MomentumScrollRailUIView: UIView {
    var onScroll: ((Double) -> Void)?

    private let pillLayer: CALayer = {
        let layer = CALayer()
        layer.backgroundColor = UIColor.white.withAlphaComponent(0.14).cgColor
        layer.cornerRadius = 1.5
        return layer
    }()

    private var lastY: CGFloat?
    private var lastTime: TimeInterval = 0
    private var velocityY: Double = 0
    private var displayLink: CADisplayLink?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.addSublayer(pillLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        stopMomentum()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w: CGFloat = 3
        let h: CGFloat = 38
        pillLayer.frame = CGRect(
            x: (bounds.width - w) * 0.5,
            y: (bounds.height - h) * 0.5,
            width: w,
            height: h
        )
    }

    private func setActiveAppearance(_ active: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.16)
        pillLayer.backgroundColor = UIColor.white.withAlphaComponent(active ? 0.42 : 0.14).cgColor
        pillLayer.transform = active ? CATransform3DMakeScale(1.15, 1.32, 1) : CATransform3DIdentity
        CATransaction.commit()
    }

    private func stopMomentum() {
        displayLink?.invalidate()
        displayLink = nil
        velocityY = 0
    }

    private func startMomentum() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(stepMomentum(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func stepMomentum(_ link: CADisplayLink) {
        let dt = max(0.004, min(0.033, link.targetTimestamp - link.timestamp))
        velocityY *= pow(0.91, dt * 60.0)
        if abs(velocityY) < 28 {
            stopMomentum()
            setActiveAppearance(false)
            return
        }
        onScroll?(velocityY * dt)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        stopMomentum()
        guard let t = touches.first else { return }
        lastY = t.location(in: self).y
        lastTime = CACurrentMediaTime()
        setActiveAppearance(true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first, let prevY = lastY else { return }
        let now = CACurrentMediaTime()
        let y = t.location(in: self).y
        let dt = max(0.004, min(0.08, now - lastTime))
        let dy = Double(prevY - y) * 2.35
        if abs(dy) >= 0.4 {
            onScroll?(dy)
            let instV = dy / dt
            velocityY = velocityY * 0.45 + instV * 0.55
        }
        lastY = y
        lastTime = now
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        lastY = nil
        if abs(velocityY) > 120 && (CACurrentMediaTime() - lastTime) < 0.09 {
            startMomentum()
        } else {
            velocityY = 0
            setActiveAppearance(false)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        lastY = nil
        stopMomentum()
        setActiveAppearance(false)
    }
}

// MARK: - Zero-Lag Native Direct Keyboard (Real-Time IME Commit + Native Accessory Shortcut Bar)

private struct DirectRemoteKeyboardHost: UIViewRepresentable {
    @Binding var isActive: Bool
    let onText: (String) -> Void
    let onKey: (String, [String]) -> Void
    let onSwitchToVirtualKeyboard: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> DirectRemoteTextField {
        let field = DirectRemoteTextField()
        field.delegate = context.coordinator
        field.keyboardAppearance = .dark
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.returnKeyType = .send
        field.onBackspaceEmpty = {
            onKey("backspace", [])
        }
        field.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        field.inputAccessoryView = context.coordinator.makeAccessoryBar(for: field)
        return field
    }

    func updateUIView(_ uiView: DirectRemoteTextField, context: Context) {
        context.coordinator.parent = self
        uiView.onBackspaceEmpty = {
            onKey("backspace", [])
        }
        if isActive {
            if !uiView.isFirstResponder {
                uiView.becomeFirstResponder()
            }
        } else {
            if uiView.isFirstResponder {
                uiView.resignFirstResponder()
            }
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: DirectRemoteKeyboardHost

        init(parent: DirectRemoteKeyboardHost) {
            self.parent = parent
        }

        @objc func editingChanged(_ textField: UITextField) {
            // Wait until Chinese/Japanese IME composition finishes (markedTextRange == nil)
            guard textField.markedTextRange == nil else { return }
            let committed = textField.text ?? ""
            guard !committed.isEmpty else { return }
            textField.text = ""
            parent.onText(committed)
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            if let remaining = textField.text, !remaining.isEmpty {
                textField.text = ""
                parent.onText(remaining)
            }
            parent.onKey("enter", [])
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            return false
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            if parent.isActive {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.isActive = false
                }
            }
        }

        func makeAccessoryBar(for field: DirectRemoteTextField) -> UIView {
            let bar = UIView(frame: CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: 44))
            bar.backgroundColor = UIColor(red: 0.082, green: 0.088, blue: 0.102, alpha: 0.98)

            let topLine = UIView()
            topLine.backgroundColor = UIColor.white.withAlphaComponent(0.12)
            topLine.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(topLine)

            let scroll = UIScrollView()
            scroll.showsHorizontalScrollIndicator = false
            scroll.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(scroll)

            let stack = UIStackView()
            stack.axis = .horizontal
            stack.spacing = 6
            stack.alignment = .center
            stack.translatesAutoresizingMaskIntoConstraints = false
            scroll.addSubview(stack)

            var virtualCfg = UIButton.Configuration.filled()
            virtualCfg.title = "全键"
            virtualCfg.baseBackgroundColor = UIColor.systemBlue.withAlphaComponent(0.32)
            virtualCfg.baseForegroundColor = .white
            virtualCfg.cornerStyle = .medium
            virtualCfg.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
            virtualCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = .systemFont(ofSize: 12.5, weight: .semibold)
                return out
            }
            let virtualBtn = UIButton(configuration: virtualCfg, primaryAction: UIAction { [weak self, weak field] _ in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                field?.resignFirstResponder()
                self?.parent.onSwitchToVirtualKeyboard()
            })
            stack.addArrangedSubview(virtualBtn)

            let keys: [(String, String, [String])] = [
                ("Esc", "esc", []),
                ("Tab", "tab", []),
                ("⌘C", "c", ["cmd"]),
                ("⌘V", "v", ["cmd"]),
                ("⌘Z", "z", ["cmd"]),
                ("⌘A", "a", ["cmd"]),
                ("⌘S", "s", ["cmd"]),
                ("⌘↵", "enter", ["cmd"]),
                ("↑", "up", []),
                ("↓", "down", []),
                ("←", "left", []),
                ("→", "right", []),
            ]

            for (title, keyName, mods) in keys {
                var config = UIButton.Configuration.filled()
                config.title = title
                config.baseBackgroundColor = UIColor(red: 0.145, green: 0.153, blue: 0.175, alpha: 1.0)
                config.baseForegroundColor = .white
                config.cornerStyle = .medium
                config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
                config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                    var out = incoming
                    out.font = .systemFont(ofSize: 12.5, weight: .semibold)
                    return out
                }
                let btn = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    self?.parent.onKey(keyName, mods)
                })
                stack.addArrangedSubview(btn)
            }

            var dismissConfig = UIButton.Configuration.filled()
            dismissConfig.image = UIImage(systemName: "keyboard.chevron.compact.down")
            dismissConfig.baseBackgroundColor = UIColor.white.withAlphaComponent(0.14)
            dismissConfig.baseForegroundColor = .white
            dismissConfig.cornerStyle = .medium
            dismissConfig.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
            let dismissBtn = UIButton(configuration: dismissConfig, primaryAction: UIAction { [weak self, weak field] _ in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                field?.resignFirstResponder()
                self?.parent.isActive = false
            })
            dismissBtn.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(dismissBtn)

            NSLayoutConstraint.activate([
                topLine.topAnchor.constraint(equalTo: bar.topAnchor),
                topLine.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
                topLine.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
                topLine.heightAnchor.constraint(equalToConstant: 0.5),

                dismissBtn.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
                dismissBtn.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
                dismissBtn.heightAnchor.constraint(equalToConstant: 32),

                scroll.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 8),
                scroll.trailingAnchor.constraint(equalTo: dismissBtn.leadingAnchor, constant: -8),
                scroll.topAnchor.constraint(equalTo: bar.topAnchor),
                scroll.bottomAnchor.constraint(equalTo: bar.bottomAnchor),

                stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
                stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
                stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
                stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            ])

            return bar
        }
    }
}

private final class DirectRemoteTextField: UITextField {
    var onBackspaceEmpty: (() -> Void)?

    override func deleteBackward() {
        let wasEmpty = (text ?? "").isEmpty && markedTextRange == nil
        super.deleteBackward()
        if wasEmpty {
            onBackspaceEmpty?()
        }
    }
}

// MARK: - Full-Featured Mac / Windows Remote Virtual Keyboard (Sticky Modifiers + Fn/Nav + Key Repeat + IME Switch)

private enum StickyModState {
    case off
    case oneShot
    case locked

    var isActive: Bool { self != .off }
}

private struct RemoteVirtualKeyboardView: View {
    @Binding var isWindowsLayout: Bool
    let isCompactLandscape: Bool
    let onKey: (String, [String]) -> Void
    let onText: (String) -> Void
    let onSwitchToSystemIME: () -> Void
    let onDismiss: () -> Void

    @State private var showFnPage = false
    @State private var ctrlState: StickyModState = .off
    @State private var altState: StickyModState = .off
    @State private var shiftState: StickyModState = .off
    @State private var cmdState: StickyModState = .off

    private var activeModifiers: [String] {
        var mods: [String] = []
        if ctrlState.isActive { mods.append("ctrl") }
        if altState.isActive { mods.append("alt") }
        if shiftState.isActive { mods.append("shift") }
        if cmdState.isActive { mods.append("cmd") }
        return mods
    }

    private var hasNonShiftModifier: Bool {
        ctrlState.isActive || altState.isActive || cmdState.isActive
    }

    private func consumeOneShotModifiers() {
        if ctrlState == .oneShot { ctrlState = .off }
        if altState == .oneShot { altState = .off }
        if shiftState == .oneShot { shiftState = .off }
        if cmdState == .oneShot { cmdState = .off }
    }

    private func toggleSticky(_ state: Binding<StickyModState>) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        switch state.wrappedValue {
        case .off: state.wrappedValue = .oneShot
        case .oneShot: state.wrappedValue = .locked
        case .locked: state.wrappedValue = .off
        }
    }

    private func sendNamedKey(_ key: String, extraModifiers: [String] = []) {
        let combined = Array(Set(activeModifiers + extraModifiers))
        onKey(key, combined)
        consumeOneShotModifiers()
    }

    private func sendPrintable(normal: String, shifted: String, keyName: String) {
        if hasNonShiftModifier {
            sendNamedKey(keyName)
        } else if shiftState.isActive {
            onText(shifted)
            consumeOneShotModifiers()
        } else {
            onText(normal)
        }
    }

    private var keyHeight: CGFloat { isCompactLandscape ? 31 : 36 }
    private var rowSpacing: CGFloat { isCompactLandscape ? 4 : 5.5 }
    private var keySpacing: CGFloat { isCompactLandscape ? 3.5 : 4 }

    var body: some View {
        VStack(spacing: rowSpacing) {
            // Top sticky modifiers & mode bar
            topModifierStrip

            if showFnPage {
                fnAndNavigationPage
            } else {
                qwertyMainPage
            }
        }
        .padding(.horizontal, isCompactLandscape ? 8 : 6)
        .padding(.vertical, isCompactLandscape ? 7 : 8)
        .background(
            isCompactLandscape
                ? Color(red: 0.06, green: 0.065, blue: 0.08).opacity(0.86)
                : Color.white.opacity(0.045),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
    }

    private var topModifierStrip: some View {
        HStack(spacing: keySpacing) {
            actionKey("Esc", width: isCompactLandscape ? 40 : 38) {
                sendNamedKey("esc")
            }
            actionKey("Tab", width: isCompactLandscape ? 40 : 38) {
                sendNamedKey("tab")
            }

            stickyModKey(isWindowsLayout ? "Ctrl" : "⌃", state: $ctrlState)
            stickyModKey(isWindowsLayout ? "Alt" : "⌥", state: $altState)
            stickyModKey(isWindowsLayout ? "Win" : "⌘", state: $cmdState)
            stickyModKey("⇧", state: $shiftState)

            Spacer(minLength: 2)

            pillToggle(showFnPage ? "ABC" : "Fn", active: showFnPage) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(.easeInOut(duration: 0.14)) {
                    showFnPage.toggle()
                }
            }

            pillToggle(isWindowsLayout ? "Win" : "Mac", active: false) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                isWindowsLayout.toggle()
            }

            pillToggle("中", active: false) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onSwitchToSystemIME()
            }

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onDismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.65))
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(TactileScaleButtonStyle())
        }
    }

    // MARK: - Main Mac / Win QWERTY + Code Symbols + Arrow Cluster

    private var qwertyMainPage: some View {
        let shifted = shiftState.isActive
        let row1: [(String, String, String)] = [
            ("`", "~", "`"), ("1", "!", "1"), ("2", "@", "2"), ("3", "#", "3"),
            ("4", "$", "4"), ("5", "%", "5"), ("6", "^", "6"), ("7", "&", "7"),
            ("8", "*", "8"), ("9", "(", "9"), ("0", ")", "0"), ("-", "_", "-"), ("=", "+", "="),
        ]
        let row2: [(String, String, String)] = [
            ("q", "Q", "q"), ("w", "W", "w"), ("e", "E", "e"), ("r", "R", "r"),
            ("t", "T", "t"), ("y", "Y", "y"), ("u", "U", "u"), ("i", "I", "i"),
            ("o", "O", "o"), ("p", "P", "p"), ("[", "{", "["), ("]", "}", "]"),
        ]
        let row3: [(String, String, String)] = [
            ("a", "A", "a"), ("s", "S", "s"), ("d", "D", "d"), ("f", "F", "f"),
            ("g", "G", "g"), ("h", "H", "h"), ("j", "J", "j"), ("k", "K", "k"),
            ("l", "L", "l"), (";", ":", ";"), ("'", "\"", "'"), ("\\", "|", "\\"),
        ]
        let row4: [(String, String, String)] = [
            ("z", "Z", "z"), ("x", "X", "x"), ("c", "C", "c"), ("v", "V", "v"),
            ("b", "B", "b"), ("n", "N", "n"), ("m", "M", "m"),
            (",", "<", ","), (".", ">", "."), ("/", "?", "/"),
        ]

        return VStack(spacing: rowSpacing) {
            HStack(spacing: keySpacing) {
                ForEach(row1, id: \.2) { normal, upper, keyName in
                    charKey(shifted ? upper : normal) {
                        sendPrintable(normal: normal, shifted: upper, keyName: keyName)
                    }
                }
            }

            HStack(spacing: keySpacing) {
                ForEach(row2, id: \.2) { normal, upper, keyName in
                    charKey(shifted ? upper : normal) {
                        sendPrintable(normal: normal, shifted: upper, keyName: keyName)
                    }
                }
            }

            HStack(spacing: keySpacing) {
                ForEach(row3, id: \.2) { normal, upper, keyName in
                    charKey(shifted ? upper : normal) {
                        sendPrintable(normal: normal, shifted: upper, keyName: keyName)
                    }
                }
            }

            HStack(spacing: keySpacing) {
                ForEach(row4, id: \.2) { normal, upper, keyName in
                    charKey(shifted ? upper : normal) {
                        sendPrintable(normal: normal, shifted: upper, keyName: keyName)
                    }
                }
                RepeatableVirtualKey(
                    label: "⌫",
                    width: isCompactLandscape ? 48 : 44,
                    height: keyHeight,
                    fill: Color.white.opacity(0.12)
                ) {
                    sendNamedKey("backspace")
                }
            }

            // Bottom row: Space + Return + Dedicated Arrow Cluster (all repeatable)
            HStack(spacing: keySpacing) {
                RepeatableVirtualKey(
                    label: "Space",
                    width: nil,
                    height: keyHeight,
                    fill: Color.white.opacity(0.085)
                ) {
                    if hasNonShiftModifier {
                        sendNamedKey("space")
                    } else {
                        onText(" ")
                    }
                }

                actionKey("↵", width: isCompactLandscape ? 54 : 50, accent: true) {
                    sendNamedKey("enter")
                }

                RepeatableVirtualKey(label: "←", width: 34, height: keyHeight, fill: Color.white.opacity(0.10)) {
                    sendNamedKey("left")
                }
                RepeatableVirtualKey(label: "↑", width: 34, height: keyHeight, fill: Color.white.opacity(0.10)) {
                    sendNamedKey("up")
                }
                RepeatableVirtualKey(label: "↓", width: 34, height: keyHeight, fill: Color.white.opacity(0.10)) {
                    sendNamedKey("down")
                }
                RepeatableVirtualKey(label: "→", width: 34, height: keyHeight, fill: Color.white.opacity(0.10)) {
                    sendNamedKey("right")
                }
            }
        }
    }

    // MARK: - Fn (F1-F12) + Navigation + High-Frequency Combos Page

    private var fnAndNavigationPage: some View {
        let primaryMod = isWindowsLayout ? "ctrl" : "cmd"
        let primaryLabel = isWindowsLayout ? "Ctrl" : "⌘"

        return VStack(spacing: rowSpacing) {
            HStack(spacing: keySpacing) {
                ForEach(1...6, id: \.self) { n in
                    actionKey("F\(n)") { sendNamedKey("f\(n)") }
                }
            }

            HStack(spacing: keySpacing) {
                ForEach(7...12, id: \.self) { n in
                    actionKey("F\(n)") { sendNamedKey("f\(n)") }
                }
            }

            HStack(spacing: keySpacing) {
                actionKey("Home") { sendNamedKey("home") }
                actionKey("End") { sendNamedKey("end") }
                actionKey("PgUp") { sendNamedKey("pageup") }
                actionKey("PgDn") { sendNamedKey("pagedown") }
                RepeatableVirtualKey(label: "⌦ Del", width: nil, height: keyHeight, fill: Color.white.opacity(0.12)) {
                    sendNamedKey("forwarddelete")
                }
            }

            HStack(spacing: keySpacing) {
                actionKey("⌃C 中断") { onKey("c", ["ctrl"]) }
                actionKey(isWindowsLayout ? "Win 搜索" : "⌘Space") {
                    if isWindowsLayout {
                        onKey("space", ["win"])
                    } else {
                        onKey("space", ["cmd"])
                    }
                }
                actionKey(isWindowsLayout ? "Alt+Tab" : "⌘Tab") {
                    onKey("tab", [isWindowsLayout ? "alt" : "cmd"])
                }
                actionKey("\(primaryLabel)⇧P") {
                    onKey("p", [primaryMod, "shift"])
                }
                actionKey("\(primaryLabel)W") {
                    onKey("w", [primaryMod])
                }
            }

            HStack(spacing: keySpacing) {
                actionKey("\(primaryLabel)C") { onKey("c", [primaryMod]) }
                actionKey("\(primaryLabel)V") { onKey("v", [primaryMod]) }
                actionKey("\(primaryLabel)Z") { onKey("z", [primaryMod]) }
                actionKey("\(primaryLabel)A") { onKey("a", [primaryMod]) }
                actionKey("\(primaryLabel)S") { onKey("s", [primaryMod]) }
                actionKey("\(primaryLabel)F") { onKey("f", [primaryMod]) }
            }
        }
    }

    // MARK: - Keycap Primitives

    private func charKey(_ title: String, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Text(title)
                .font(.system(size: isCompactLandscape ? 13 : 14.5, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.92))
                .frame(maxWidth: .infinity)
                .frame(height: keyHeight)
                .background(Color.white.opacity(0.085), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(TactileScaleButtonStyle())
    }

    private func actionKey(_ title: String, width: CGFloat? = nil, accent: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Text(title)
                .font(.system(size: isCompactLandscape ? 11 : 12, weight: .semibold, design: .rounded))
                .foregroundStyle(accent ? .white : .white.opacity(0.88))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: width == nil ? .infinity : nil)
                .frame(width: width, height: keyHeight)
                .background(
                    accent ? Color.accentColor.opacity(0.75) : Color.white.opacity(0.105),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
        }
        .buttonStyle(TactileScaleButtonStyle())
    }

    private func stickyModKey(_ title: String, state: Binding<StickyModState>) -> some View {
        let current = state.wrappedValue
        return Button {
            toggleSticky(state)
        } label: {
            HStack(spacing: 2.5) {
                if current == .locked {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 4, height: 4)
                }
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .lineLimit(1)
            }
            .foregroundStyle(current.isActive ? .white : .white.opacity(0.78))
            .padding(.horizontal, 7)
            .frame(height: 28)
            .background(
                current == .locked
                    ? Color.accentColor
                    : (current == .oneShot ? Color.accentColor.opacity(0.48) : Color.white.opacity(0.08)),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
        }
        .buttonStyle(TactileScaleButtonStyle())
    }

    private func pillToggle(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(active ? .white : .white.opacity(0.78))
                .padding(.horizontal, 7)
                .frame(height: 28)
                .background(
                    active ? Color.accentColor.opacity(0.65) : Color.white.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
        }
        .buttonStyle(TactileScaleButtonStyle())
    }
}

private struct RepeatableVirtualKey: View {
    let label: String
    let width: CGFloat?
    let height: CGFloat
    let fill: Color
    let onTrigger: () -> Void

    @State private var isPressed = false
    @State private var repeatTask: Task<Void, Never>?

    var body: some View {
        Text(label)
            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.white.opacity(0.9))
            .frame(maxWidth: width == nil ? .infinity : nil)
            .frame(width: width, height: height)
            .background(isPressed ? Color.white.opacity(0.22) : fill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .scaleEffect(isPressed ? 0.94 : 1.0)
            .animation(.easeOut(duration: 0.08), value: isPressed)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !isPressed else { return }
                        isPressed = true
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onTrigger()
                        repeatTask?.cancel()
                        repeatTask = Task {
                            try? await Task.sleep(nanoseconds: 340_000_000)
                            while !Task.isCancelled {
                                await MainActor.run {
                                    onTrigger()
                                }
                                try? await Task.sleep(nanoseconds: 68_000_000)
                            }
                        }
                    }
                    .onEnded { _ in
                        isPressed = false
                        repeatTask?.cancel()
                        repeatTask = nil
                    }
            )
            .onDisappear {
                repeatTask?.cancel()
                repeatTask = nil
            }
    }
}
