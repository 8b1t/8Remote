#if os(iOS)
import SwiftUI
import UIKit
import ReplayKit
import Network
import VideoToolbox
import Darwin

/// Foreground-only, app-content sharing. ReplayKit owns the system consent UI.
struct MobileHostView: View {
    @ObservedObject var session: MobileHostSession
    @Environment(\.scenePhase) private var scenePhase
    @State private var invitationCopied = false

    var body: some View {
        Form {
            Section {
                EightRemoteStatusBadge(tone: MobileHostStatusTone.of(state: session.state, running: session.running),
                                       title: session.state,
                                       detail: "Shares this app's content over local Wi-Fi. View only.")
                    .padding(.vertical, 4)
                    .accessibilityLabel("Sharing status: \(session.state). Shares this app's content over local Wi-Fi. View only.")
                if session.running, let invitation = session.invitation {
                    ShareLink(item: invitation) { Label("Share Invitation", systemImage: "square.and.arrow.up") }
                    Button(invitationCopied ? "Copied" : "Copy Invitation", systemImage: "doc.on.doc") {
                        session.copyInvitation()
                        invitationCopied = true
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            invitationCopied = false
                        }
                    }
                }
                // Start and Stop keep their own rows, so a double tap on Stop cannot land on Start.
                Button("Start Sharing") { session.start() }
                    .fontWeight(.semibold)
                    .disabled(session.running)
                Button("Stop Sharing", role: .destructive) { session.stop() }
                    .disabled(!session.running)
            } header: {
                Text("Share this app")
            } footer: {
                Text("Send the invitation to another 8Remote client on the same Wi-Fi. Use only a trusted device. A private Wi-Fi IPv4 address is required.")
            }
            Section {
                Label("Keep this app open. Only this app's content is shared. Sharing stops when it leaves the foreground.",
                      systemImage: "app.badge")
                Label("Remote control is unavailable.", systemImage: "hand.raised")
            } header: {
                Text("How it works")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .tint(EightRemoteStyle.accent)
        .onChange(of: session.invitation) { _, _ in invitationCopied = false }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { session.stop() }
        }
        .onDisappear { session.stop() }
    }
}

@MainActor
final class MobileHostSession: NSObject, ObservableObject, RPScreenRecorderDelegate {
    @Published private(set) var state = "Stopped"
    @Published private(set) var running = false
    @Published private(set) var invitation: String?
    private var generation = UUID()
    private var pipeline: MobileHostPipeline?
    private var startingCapture = false
    private var stoppingCapture = false

    func start() {
        guard #available(iOS 17.4, *) else {
            state = "App sharing requires iOS 17.4 or later."
            return
        }
        guard !running, !startingCapture, !stoppingCapture,
              UIApplication.shared.applicationState == .active else { return }
        guard RPScreenRecorder.shared().isAvailable, let address = Self.wifiAddress() else {
            state = "Screen capture and a private Wi-Fi address are required."
            return
        }
        generation = UUID()
        let id = generation
        running = true
        state = "Requesting screen recording…"
        startingCapture = true
        let worker = MobileHostPipeline { [weak self] event in
            Task { @MainActor in
                guard let self, self.generation == id else { return }
                switch event {
                case .listening(let invitation): self.invitation = invitation.url; self.state = "Waiting for a viewer"
                case .streaming: self.invitation = nil; self.state = "Sharing this app (view only)"
                case .failed: self.stop(message: "Sharing stopped. Start again to create a new invitation.")
                }
            }
        }
        pipeline = worker
        let recorder = RPScreenRecorder.shared()
        recorder.delegate = self
        recorder.isMicrophoneEnabled = false
        recorder.startCapture(handler: { [weak worker] sample, kind, error in
            if error != nil { worker?.fail(); return }
            if kind == .video { worker?.offer(sample) }
        }, completionHandler: { [self, weak worker] error in
            Task { @MainActor in
                self.startingCapture = false
                guard self.generation == id, self.running, error == nil,
                      UIApplication.shared.applicationState != .background else {
                    self.stop(message: error == nil ? "Stopped" : "Screen recording was not started.")
                    return
                }
                worker?.listen(address: address)
            }
        })
    }

    nonisolated func screenRecorderDidChangeAvailability(_ screenRecorder: RPScreenRecorder) {
        Task { @MainActor [weak self] in
            if !screenRecorder.isAvailable { self?.stop(message: "Screen recording is unavailable.") }
        }
    }

    nonisolated func screenRecorder(_ screenRecorder: RPScreenRecorder,
                                    didStopRecordingWith previewViewController: RPPreviewViewController?, error: Error?) {
        Task { @MainActor [weak self] in self?.stop(message: "Screen recording stopped.") }
    }

    func copyInvitation() {
        guard let invitation else { return }
        UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: invitation]],
                                     options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
    }

    func stop() { stop(message: "Stopped") }
    private func stop(message: String) {
        generation = UUID()
        running = false; invitation = nil
        pipeline?.stop(); pipeline = nil
        state = message
        let recorder = RPScreenRecorder.shared()
        if recorder.isRecording, !stoppingCapture {
            stoppingCapture = true
            recorder.stopCapture { [weak self] _ in Task { @MainActor in self?.stoppingCapture = false } }
        }
    }

    private static func wifiAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var item = list
        while let current = item {
            defer { item = current.pointee.ifa_next }
            guard String(cString: current.pointee.ifa_name) == "en0",
                  current.pointee.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  let address = current.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let literal = String(cString: host)
                if LocalRouteAddress.normalized(literal) != nil { return literal }
            }
        }
        return nil
    }
}

private final class MobileHostPipeline: @unchecked Sendable {
    enum Event { case listening(ConnectionInvite), streaming, failed }
    private let queue = DispatchQueue(label: "8Remote.mobile-host", qos: .userInteractive)
    private let lock = NSLock()
    private var newest: CMSampleBuffer?
    private var deliveryPending = false
    private var retired = false
    private let report: (Event) -> Void
    // Remaining state belongs exclusively to queue.
    private var listener: NWListener?
    private var channel: SecureChannel?
    private var encoder: VTCompressionSession?
    private var dimensions: (Int, Int)?
    private var ready = false
    private var busy = false
    private var feedback = false
    private var feedbackRequested = false
    private var awaiting: UInt64?
    private var timestamp: UInt64 = 0
    private var timer: DispatchSourceTimer?
    private var deadline = ProcessInfo.processInfo.systemUptime + 120
    init(report: @escaping (Event) -> Void) { self.report = report }

    func listen(address: String) {
        queue.async { [self] in
            guard !isRetired else { return }
            do {
                let parameters = SecureChannel.tcpParameters()
                parameters.requiredInterfaceType = .wifi
                parameters.requiredLocalEndpoint = .hostPort(host: .init(address), port: .any)
                let listener = try NWListener(using: parameters)
                self.listener = listener
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    guard let self, !self.isRetired else { return }
                    switch state {
                    case .ready:
                        guard let port = listener?.port, let invite = try? ConnectionInvite.make(host: address, port: port.rawValue) else { self.fail(); return }
                        listener?.newConnectionHandler = { [weak self] connection in self?.admit(connection, key: invite.key) }
                        self.report(.listening(invite))
                    case .failed, .cancelled: self.fail()
                    default: break
                    }
                }
                listener.start(queue: queue)
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + 1, repeating: 1)
                timer.setEventHandler { [weak self] in
                    guard let self else { return }
                    if ProcessInfo.processInfo.systemUptime > self.deadline { self.fail() }
                }
                self.timer = timer; timer.resume()
            } catch { fail() }
        }
    }
    private var isRetired: Bool { lock.lock(); defer { lock.unlock() }; return retired }
    func offer(_ sample: CMSampleBuffer) {
        lock.lock()
        guard !retired else { lock.unlock(); return }
        newest = sample
        let schedule = !deliveryPending
        deliveryPending = true
        lock.unlock()
        if schedule { queue.async { [weak self] in self?.pump() } }
    }
    func fail() { if retire() { report(.failed) } }
    func stop() { _ = retire() }
    @discardableResult private func retire() -> Bool {
        lock.lock()
        guard !retired else { lock.unlock(); return false }
        retired = true; newest = nil; lock.unlock()
        queue.async { [self] in
            ready = false; timer?.cancel(); timer = nil
            listener?.stateUpdateHandler = nil; listener?.cancel(); listener = nil
            channel?.onClose = nil; channel?.close(); channel = nil
            if let encoder { VTCompressionSessionInvalidate(encoder) }
            encoder = nil
        }
        return true
    }
    private func admit(_ connection: NWConnection, key: Data) {
        guard !isRetired, channel == nil else { connection.cancel(); return }
        let channel = SecureChannel(connection: connection, role: .host, secret: key)
        self.channel = channel
        deadline = ProcessInfo.processInfo.systemUptime + 10
        channel.onReady = { [weak self] in self?.queue.async { [weak self] in
            guard let self, !self.isRetired else { return }
            self.ready = true; self.deadline = ProcessInfo.processInfo.systemUptime + 15
            self.listener?.stateUpdateHandler = nil; self.listener?.cancel(); self.listener = nil
            self.report(.streaming); self.pump()
        } }
        channel.onMessage = { [weak self] message in self?.queue.sync { self?.receive(message) } }
        channel.onClose = { [weak self] _ in self?.fail() }
        channel.start()
    }
    private func receive(_ message: ChannelMessage) {
        guard !isRetired else { return }
        switch message {
        case .status(let data):
            guard let control = try? VideoFeedback.decode(data) else { return }
            switch control {
            case .request:
                guard !feedback, !feedbackRequested else { fail(); return }
                feedbackRequested = true
                pump()
            case .decoded(let stamp):
                guard feedback, awaiting == stamp else { fail(); return }
                awaiting = nil; deadline = ProcessInfo.processInfo.systemUptime + 15; pump()
            case .accepted: fail()
            }
        case .input: break // View-only: never inject system or app input.
        case .disconnect: fail()
        default: break
        }
    }
    private func pump() {
        guard !isRetired, ready, !busy, awaiting == nil else { return }
        // Accept between frames so a pre-negotiation legacy frame never enters
        // the acknowledgment window. Channel FIFO orders acceptance before video.
        if feedbackRequested {
            feedbackRequested = false; feedback = true
            channel?.send(.status(VideoFeedback.accepted.encode()))
        }
        lock.lock(); let sample = newest; newest = nil; deliveryPending = false; lock.unlock()
        guard let sample, CMSampleBufferDataIsReady(sample), let image = CMSampleBufferGetImageBuffer(sample) else { return }
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        guard width > 0, height > 0, width <= 4096, height <= 4096, width % 2 == 0, height % 2 == 0 else { fail(); return }
        do {
            if dimensions?.0 != width || dimensions?.1 != height {
                if let encoder { VTCompressionSessionInvalidate(encoder) }
                encoder = try HostVideoEncoder.makeEncoder(width: width, height: height, bitrate: 8_000_000, frameRate: 30)
                dimensions = (width, height)
            }
            guard let encoder else { fail(); return }
            busy = true; timestamp = max(timestamp + 1, DispatchTime.now().uptimeNanoseconds / 1_000)
            let stamp = timestamp
            let result = VTCompressionSessionEncodeFrame(encoder, imageBuffer: image,
                presentationTimeStamp: CMTime(value: Int64(stamp), timescale: 1_000_000), duration: CMTime(value: 1, timescale: 30),
                frameProperties: nil, infoFlagsOut: nil) { [weak self] status, flags, output in
                self?.queue.async { [weak self] in
                    guard let self, !self.isRetired else { return }
                    guard status == noErr, !flags.contains(.frameDropped), let output else { self.fail(); return }
                    self.send(output, stamp: stamp, width: width, height: height)
                }
            }
            if result != noErr { fail() }
        } catch { fail() }
    }
    private func send(_ sample: CMSampleBuffer, stamp: UInt64, width: Int, height: Int) {
        do {
            guard let format = CMSampleBufferGetFormatDescription(sample), let block = CMSampleBufferGetDataBuffer(sample),
                  let keyframe = HostVideoEncoder.keyframeFlag(for: sample) else { fail(); return }
            let count = CMBlockBufferGetDataLength(block)
            guard count > 0, count < VideoPacket.maximumBytes else { fail(); return }
            var bytes = Data(count: count)
            let copied = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: $0.baseAddress!) }
            guard copied == noErr else { fail(); return }
            var sets: [Data] = []
            if keyframe {
                for index in 0..<2 {
                    var pointer: UnsafePointer<UInt8>?, size = 0, total = 0
                    guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: &total, nalUnitHeaderLengthOut: nil) == noErr,
                          let pointer, size > 0, size <= 65535 else { fail(); return }
                    sets.append(Data(bytes: pointer, count: size))
                }
            }
            let packet = try VideoPacket(timestampUs: stamp, width: UInt16(width), height: UInt16(height), isKeyframe: keyframe, parameterSets: sets, avcc: bytes).encode()
            if feedback { awaiting = stamp }
            channel?.send(.video(packet)) { [weak self] success in self?.queue.async { [weak self] in
                guard let self, !self.isRetired else { return }
                guard success else { self.fail(); return }
                self.busy = false
                if !self.feedback { self.deadline = ProcessInfo.processInfo.systemUptime + 15 }
                self.pump()
            } }
        } catch { fail() }
    }
}
#endif
