#if DEBUG
import Combine
import Foundation

/// The same hardware decoder used by the app; no synthetic frame is presented as a live screen.
final class DebugQuicMediaDecoder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "8Remote.quic-media-decode", qos: .userInteractive)
    private var decoder: VideoDecoder?
    func decode(_ packet: VideoPacket, reset: Bool, completion: @escaping (Bool, Double) -> Void) {
        queue.async {
            let start = DispatchTime.now().uptimeNanoseconds
            do {
                if reset { self.decoder = VideoDecoder(preferNV12: true) { _, _ in } }
                guard let decoder = self.decoder else { throw RemoteError.invalid("Missing reference decoder.") }
                _ = try decoder.decode(packet)
                completion(true, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            } catch { completion(false, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6) }
        }
    }
}

@MainActor
final class DebugQuicMediaClient: ObservableObject {
    @Published private(set) var state = "Ready"
    private var endpoint: DebugQuicMediaEndpoint?
    static var reportURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("8Remote/quic-media-probe.json")
    }
    func start() throws {
        let decoder = DebugQuicMediaDecoder()
        let endpoint = try DebugQuicMediaEndpoint(environment: ProcessInfo.processInfo.environment, fixture: nil,
                                                 reportURL: Self.reportURL, decode: decoder.decode)
        self.endpoint = endpoint
        try endpoint.start()
        state = "Testing reliable keyframes and hardware decode over QUIC"
    }
    func stop(reason: DebugQuicMediaEndpoint.EndReason = .callerStopped) {
        endpoint?.stop(reason: reason); endpoint = nil; state = "Stopped"
    }
}
#endif
