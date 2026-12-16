import Foundation
@main
struct QuicMediaServer {
    static func main() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["EIGHTREMOTE_MEDIA_FIXTURE"], path.hasPrefix("/"),
              let report = environment["EIGHTREMOTE_MEDIA_REPORT"], report.hasPrefix("/") else {
            throw RemoteError.invalid("Missing media fixture or report.")
        }
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        let fixture = try TransportReplayFixture.decode(handle.read(upToCount: TransportReplayFixture.maximumBytes + 1) ?? Data(), forMediaRecovery: true)
        let server = try DebugQuicMediaEndpoint(environment: environment, fixture: fixture, reportURL: URL(fileURLWithPath: report))
        try server.start()
        let deadline = Date().addingTimeInterval(335)
        while !server.isStopped, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        server.stop()
        Thread.sleep(forTimeInterval: 0.3)
    }
}
