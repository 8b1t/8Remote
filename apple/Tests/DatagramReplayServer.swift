import Foundation

@main
struct DatagramReplayServer {
    static func main() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["EIGHTREMOTE_DATAGRAM_FIXTURE"],
              let report = environment["EIGHTREMOTE_DATAGRAM_REPORT"] else {
            throw RemoteError.invalid("Specify the synthetic fixture and report paths.")
        }
        let url = URL(fileURLWithPath: path)
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attributes.isRegularFile == true, let size = attributes.fileSize,
              size > 0, size <= TransportReplayFixture.maximumBytes else { throw RemoteError.invalid("Fixture too large.") }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count == size else { throw RemoteError.invalid("Fixture changed while reading.") }
        let configuration = try DebugDatagramConfiguration(environment: environment)
        let endpoint = try DebugDatagramEndpoint(configuration: configuration, environment: environment,
                                                fixture: TransportReplayFixture.decode(data),
                                                reportURL: URL(fileURLWithPath: report))
        try endpoint.start()
        let deadline = Date().addingTimeInterval(Double(configuration.seconds) + 12)
        while !endpoint.isStopped, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        endpoint.stop()
        Thread.sleep(forTimeInterval: 0.2)
    }
}
