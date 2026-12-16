import ScreenCaptureKit

@main
struct CaptureDiagnosticsProbe {
    static func main() {
        var sample = CaptureDiagnostics()
        for status in [SCFrameStatus.complete, .idle, .blank, .suspended, .started, .stopped] {
            sample.recordCallback(hasImage: status == .complete, info: [.status: status.rawValue], status: status)
        }
        sample.recordCallback(hasImage: false, info: nil, status: nil)
        sample.recordCallback(hasImage: true, info: [:], status: nil)
        sample.recordCallback(hasImage: true, info: [.status: -999], status: nil)
        precondition(sample.screenCallbacks == 9 && sample.missingImage == 6)
        precondition(sample.complete == 1 && sample.idle == 1 && sample.blank == 1 && sample.suspended == 1)
        precondition(sample.started == 1 && sample.stopped == 1 && sample.unknownStatus == 1)
        precondition(sample.missingMetadata == 1 && sample.missingStatus == 1)

        sample.completeArrival.record(16.667)
        sample.completeArrival.record(25)
        sample.completeArrival.record(25.125)
        precondition(sample.completeArrival.count == 3 && sample.completeArrival.gapsOver25Milliseconds == 1)
        precondition(sample.completeArrival.maxMilliseconds == 25.125)
        precondition(sample.displayTimeArrival.count == 0)
        print("Capture diagnostics callback classification and interarrival cutoff passed")
    }
}
