import CoreVideo
import MetalKit
import QuartzCore

// Decoder, draw, and presentation callbacks share state through the renderer locks.
final class VideoRenderer: NSObject, MTKViewDelegate, @unchecked Sendable {
    struct RefreshTargetSample: Equatable, Encodable {
        let frames: UInt64
        let presentCalledAfterRenderTarget: UInt64
        let gpuAfterRenderTarget: UInt64
        let presentedOverOneMillisecondAfterTarget: UInt64
        let meanCallbackToRenderTargetMs: Double
        let meanPresentCallToRenderTargetMs: Double
        let meanGPUToRenderTargetMs: Double
        let meanGPUToExpectedPresentationMs: Double
        let meanPresentationErrorMs: Double
    }

    struct Rates: Equatable {
        var displayedFPS = 0.0
        var decodedFPS = 0.0
        var nv12DecodedFPS = 0.0
        var videoMbps = 0.0
        var meanDecodeMs = 0.0
        var maximumDecodeMs = 0.0
        var maximumDecodeGapMs = 0.0
        var maximumSourceGapMs = 0.0
        var maximumTransitDeltaMs = 0.0
        var decodeGapsOver40Ms: UInt64 = 0
        var maximumLateMs = 0.0
        var latePicturesOver40Ms: UInt64 = 0
        var meanPresentationMs = 0.0
        var maximumPresentationMs = 0.0
        var presentationGaps: UInt64 = 0
        var outOfOrderPresentationCallbacks: UInt64 = 0
        var backgroundDrawCallsPerSecond = 0.0
        var arrivalDrawCallsPerSecond = 0.0
        var mtkDrawCallsPerSecond = 0.0
        var metalDisplayLinkDrawCallsPerSecond = 0.0
        var gpuBusySkips: UInt64 = 0
        var identicalPresentedSkips: UInt64 = 0
        var duplicatePendingSubmissions: UInt64 = 0
        var pendingRedrawSkips: UInt64 = 0
        var decodedTextureGaps: UInt64 = 0
        var maximumDecodedTextureGapMs = 0.0
        var meanDrawableAcquisitionMs = 0.0
        var maximumDrawableAcquisitionMs = 0.0
        var meanFrameSelectionAgeMs = 0.0
        var meanPresentRequestToDisplayMs = 0.0
        var maximumPresentRequestToDisplayMs = 0.0
        var meanPresentRequestToGPUStartMs = 0.0
        var meanGPUExecutionMs = 0.0
        var meanGPUEndToDisplayMs = 0.0
        var metalGPUTimingSamples: UInt64 = 0
        var metalDeadlineFillSubmissions: UInt64 = 0
        var meanVsyncPhaseMs: Double?
        var refreshTargets: RefreshTargetSample?
    }

    fileprivate struct RefreshTarget {
        let callback: CFTimeInterval
        let render: CFTimeInterval
        let presentation: CFTimeInterval
        let guardedDeadline: Bool
        let filledAfterCallback: Bool
    }

    #if DEBUG
    struct RefreshTargetStatistics: Equatable {
        var frames: UInt64 = 0
        var presentCalledAfterRenderTarget: UInt64 = 0
        var gpuAfterRenderTarget: UInt64 = 0
        var presentedLate: UInt64 = 0
        var callbackToRenderTarget = 0.0
        var presentCallToRenderTarget = 0.0
        var gpuToRenderTarget = 0.0
        var gpuToExpectedPresentation = 0.0
        var presentationError = 0.0

        fileprivate mutating func record(_ target: RefreshTarget, presentCall: Double, gpuEnd: Double, presented: Double) {
            let budget = target.render - target.callback
            let presentSlack = target.render - presentCall
            let renderSlack = target.render - gpuEnd
            let expectedWait = target.presentation - gpuEnd
            let error = presented - target.presentation
            guard target.render <= target.presentation, abs(budget) <= 1, abs(renderSlack) <= 1,
                  abs(presentSlack) <= 1, abs(expectedWait) <= 1, abs(error) <= 1 else { return }
            frames += 1
            if presentSlack < 0 { presentCalledAfterRenderTarget += 1 }
            if renderSlack < 0 { gpuAfterRenderTarget += 1 }
            if error > 0.001 { presentedLate += 1 }
            callbackToRenderTarget += budget
            presentCallToRenderTarget += presentSlack
            gpuToRenderTarget += renderSlack
            gpuToExpectedPresentation += expectedWait
            presentationError += error
        }

        func sample(since previous: Self) -> RefreshTargetSample? {
            guard frames > previous.frames else { return nil }
            let count = frames - previous.frames
            let scale = 1_000 / Double(count)
            return RefreshTargetSample(
                frames: count, presentCalledAfterRenderTarget: presentCalledAfterRenderTarget - previous.presentCalledAfterRenderTarget,
                gpuAfterRenderTarget: gpuAfterRenderTarget - previous.gpuAfterRenderTarget,
                presentedOverOneMillisecondAfterTarget: presentedLate - previous.presentedLate,
                meanCallbackToRenderTargetMs: (callbackToRenderTarget - previous.callbackToRenderTarget) * scale,
                meanPresentCallToRenderTargetMs: (presentCallToRenderTarget - previous.presentCallToRenderTarget) * scale,
                meanGPUToRenderTargetMs: (gpuToRenderTarget - previous.gpuToRenderTarget) * scale,
                meanGPUToExpectedPresentationMs: (gpuToExpectedPresentation - previous.gpuToExpectedPresentation) * scale,
                meanPresentationErrorMs: (presentationError - previous.presentationError) * scale)
        }
    }

    struct NetworkTimingMaxima: Equatable {
        var decodeNanoseconds: UInt64 = 0
        var decodedACKLocalSendNanoseconds: UInt64 = 0
        var headerReadNanoseconds: UInt64 = 0
        var bodyReadNanoseconds: UInt64 = 0
        var decryptNanoseconds: UInt64 = 0
    }

    private static let collectsDiagnostics = ProcessInfo.processInfo.environment["EIGHTREMOTE_DIAGNOSTICS"] == "1"
    static let usesMetalDeadlineFill: Bool = {
        #if os(iOS)
        return ProcessInfo.processInfo.environment["EIGHTREMOTE_METAL_DEADLINE_FILL"] == "1"
            && ProcessInfo.processInfo.environment["EIGHTREMOTE_METAL_DISPLAY_LINK"] == "1"
            && ProcessInfo.processInfo.environment["EIGHTREMOTE_METAL_LATE_LATCH"] != "1"
            && !usesAVRenderer
        #else
        return false
        #endif
    }()
    static let metalDeadlineRenderMargin: CFTimeInterval = 0.002
    #endif

    struct Statistics: Equatable {
        var gpuInflightLimit = 1
        var width = 0
        var height = 0
        var decoderFormat: VideoDecoder.FormatMetadata?
        var frames: UInt64 = 0
        var nv12Frames: UInt64 = 0
        var presentedFrames: UInt64 = 0
        var encodedBytes: UInt64 = 0
        var timedDecodeCount: UInt64 = 0
        var totalDecodeNanoseconds: UInt64 = 0
        var maximumDecodeNanoseconds: UInt64 = 0
        var decodeGapsOver40Ms: UInt64 = 0
        var maximumDecodeGapNanoseconds: UInt64 = 0
        var maximumSourceGapUs: UInt64 = 0
        var maximumTransitDeltaNanoseconds: UInt64 = 0
        /// How long the picture stood although the next one was already due. A still screen sends none and is not late.
        var latePicturesOver40Ms: UInt64 = 0
        var maximumLateNanoseconds: UInt64 = 0
        #if DEBUG
        var timingMaxima = NetworkTimingMaxima()
        var peakGPUCommandsInFlight = 0
        var metalGPUTimingSamples: UInt64 = 0
        var metalDeadlineFillSubmissions: UInt64 = 0
        var totalPresentRequestToGPUStartSeconds = 0.0
        var totalGPUExecutionSeconds = 0.0
        var totalGPUEndToDisplaySeconds = 0.0
        var refreshTargets = RefreshTargetStatistics()
        #endif
        var timedPresentationCount: UInt64 = 0
        var totalPresentationSeconds: CFTimeInterval = 0
        var maximumPresentationSeconds: CFTimeInterval = 0
        var presentationGaps: UInt64 = 0
        var outOfOrderPresentationCallbacks: UInt64 = 0
        var backgroundDrawCalls: UInt64 = 0
        var arrivalDrawCalls: UInt64 = 0
        var mtkDrawCalls: UInt64 = 0
        var metalDisplayLinkDrawCalls: UInt64 = 0
        var gpuBusySkips: UInt64 = 0
        var identicalPresentedSkips: UInt64 = 0
        var duplicatePendingSubmissions: UInt64 = 0
        var pendingRedrawSkips: UInt64 = 0
        #if DEBUG
        var decodedCompletionGaps: UInt64 = 0
        var maximumDecodedCompletionGapNanoseconds: UInt64 = 0
        #endif
        var decodedTextureGaps: UInt64 = 0
        var maximumDecodedTextureGapSeconds: CFTimeInterval = 0
        var drawableAcquisitions: UInt64 = 0
        var totalDrawableAcquisitionSeconds: CFTimeInterval = 0
        var maximumDrawableAcquisitionSeconds: CFTimeInterval = 0
        var totalFrameSelectionAgeSeconds: CFTimeInterval = 0
        var totalPresentRequestToDisplaySeconds: CFTimeInterval = 0
        var maximumPresentRequestToDisplaySeconds: CFTimeInterval = 0
        var vsyncPhaseSamples: UInt64 = 0
        var totalVsyncPhaseUs: UInt64 = 0

        func rates(since previous: Statistics, elapsed: TimeInterval) -> Rates {
            guard elapsed.isFinite, elapsed >= 1,
                  frames >= previous.frames, nv12Frames >= previous.nv12Frames, presentedFrames >= previous.presentedFrames,
                  encodedBytes >= previous.encodedBytes,
                  timedDecodeCount >= previous.timedDecodeCount,
                  totalDecodeNanoseconds >= previous.totalDecodeNanoseconds,
                  decodeGapsOver40Ms >= previous.decodeGapsOver40Ms,
                  latePicturesOver40Ms >= previous.latePicturesOver40Ms,
                  timedPresentationCount >= previous.timedPresentationCount,
                  totalPresentationSeconds >= previous.totalPresentationSeconds,
                  presentationGaps >= previous.presentationGaps,
                  outOfOrderPresentationCallbacks >= previous.outOfOrderPresentationCallbacks,
                  backgroundDrawCalls >= previous.backgroundDrawCalls,
                  arrivalDrawCalls >= previous.arrivalDrawCalls,
                  mtkDrawCalls >= previous.mtkDrawCalls,
                  metalDisplayLinkDrawCalls >= previous.metalDisplayLinkDrawCalls,
                  gpuBusySkips >= previous.gpuBusySkips,
                  identicalPresentedSkips >= previous.identicalPresentedSkips,
                  duplicatePendingSubmissions >= previous.duplicatePendingSubmissions,
                  pendingRedrawSkips >= previous.pendingRedrawSkips,
                  decodedTextureGaps >= previous.decodedTextureGaps,
                  drawableAcquisitions >= previous.drawableAcquisitions,
                  totalDrawableAcquisitionSeconds >= previous.totalDrawableAcquisitionSeconds,
                  totalFrameSelectionAgeSeconds >= previous.totalFrameSelectionAgeSeconds,
                  totalPresentRequestToDisplaySeconds >= previous.totalPresentRequestToDisplaySeconds else { return Rates() }
            let timingCount = timedDecodeCount - previous.timedDecodeCount
            let decodeNanoseconds = totalDecodeNanoseconds - previous.totalDecodeNanoseconds
            let presentationCount = timedPresentationCount - previous.timedPresentationCount
            let presentationSeconds = totalPresentationSeconds - previous.totalPresentationSeconds
            let acquisitionCount = drawableAcquisitions - previous.drawableAcquisitions
            let acquisitionSeconds = totalDrawableAcquisitionSeconds - previous.totalDrawableAcquisitionSeconds
            let selectionSeconds = totalFrameSelectionAgeSeconds - previous.totalFrameSelectionAgeSeconds
            let requestSeconds = totalPresentRequestToDisplaySeconds - previous.totalPresentRequestToDisplaySeconds
            var result = Rates(
                displayedFPS: Double(presentedFrames - previous.presentedFrames) / elapsed,
                decodedFPS: Double(frames - previous.frames) / elapsed,
                nv12DecodedFPS: Double(nv12Frames - previous.nv12Frames) / elapsed,
                videoMbps: Double(encodedBytes - previous.encodedBytes) * 8 / (elapsed * 1_000_000),
                meanDecodeMs: timingCount == 0 ? 0 : Double(decodeNanoseconds) / Double(timingCount) / 1_000_000,
                maximumDecodeMs: Double(maximumDecodeNanoseconds) / 1_000_000,
                maximumDecodeGapMs: Double(maximumDecodeGapNanoseconds) / 1_000_000,
                maximumSourceGapMs: Double(maximumSourceGapUs) / 1_000,
                maximumTransitDeltaMs: Double(maximumTransitDeltaNanoseconds) / 1_000_000,
                decodeGapsOver40Ms: decodeGapsOver40Ms - previous.decodeGapsOver40Ms,
                maximumLateMs: Double(maximumLateNanoseconds) / 1_000_000,
                latePicturesOver40Ms: latePicturesOver40Ms - previous.latePicturesOver40Ms,
                meanPresentationMs: presentationCount == 0 ? 0 : presentationSeconds * 1000 / Double(presentationCount),
                maximumPresentationMs: presentationCount == 0 ? 0 : maximumPresentationSeconds * 1000,
                presentationGaps: presentationGaps - previous.presentationGaps,
                outOfOrderPresentationCallbacks: outOfOrderPresentationCallbacks - previous.outOfOrderPresentationCallbacks,
                backgroundDrawCallsPerSecond: Double(backgroundDrawCalls - previous.backgroundDrawCalls) / elapsed,
                arrivalDrawCallsPerSecond: Double(arrivalDrawCalls - previous.arrivalDrawCalls) / elapsed,
                mtkDrawCallsPerSecond: Double(mtkDrawCalls - previous.mtkDrawCalls) / elapsed,
                metalDisplayLinkDrawCallsPerSecond: Double(metalDisplayLinkDrawCalls - previous.metalDisplayLinkDrawCalls) / elapsed,
                gpuBusySkips: gpuBusySkips - previous.gpuBusySkips,
                identicalPresentedSkips: identicalPresentedSkips - previous.identicalPresentedSkips,
                duplicatePendingSubmissions: duplicatePendingSubmissions - previous.duplicatePendingSubmissions,
                pendingRedrawSkips: pendingRedrawSkips - previous.pendingRedrawSkips,
                decodedTextureGaps: decodedTextureGaps - previous.decodedTextureGaps,
                maximumDecodedTextureGapMs: maximumDecodedTextureGapSeconds * 1_000,
                meanDrawableAcquisitionMs: acquisitionCount == 0 ? 0 : acquisitionSeconds * 1_000 / Double(acquisitionCount),
                maximumDrawableAcquisitionMs: maximumDrawableAcquisitionSeconds * 1_000,
                meanFrameSelectionAgeMs: presentationCount == 0 ? 0 : selectionSeconds * 1_000 / Double(presentationCount),
                meanPresentRequestToDisplayMs: presentationCount == 0 ? 0 : requestSeconds * 1_000 / Double(presentationCount),
                maximumPresentRequestToDisplayMs: maximumPresentRequestToDisplaySeconds * 1_000
            )
            #if DEBUG
            if metalDeadlineFillSubmissions >= previous.metalDeadlineFillSubmissions {
                result.metalDeadlineFillSubmissions = metalDeadlineFillSubmissions - previous.metalDeadlineFillSubmissions
            }
            result.refreshTargets = refreshTargets.sample(since: previous.refreshTargets)
            if metalGPUTimingSamples >= previous.metalGPUTimingSamples {
                let count = metalGPUTimingSamples - previous.metalGPUTimingSamples
                result.metalGPUTimingSamples = count
                if count > 0 {
                    let scale = 1_000 / Double(count)
                    result.meanPresentRequestToGPUStartMs = (totalPresentRequestToGPUStartSeconds - previous.totalPresentRequestToGPUStartSeconds) * scale
                    result.meanGPUExecutionMs = (totalGPUExecutionSeconds - previous.totalGPUExecutionSeconds) * scale
                    result.meanGPUEndToDisplayMs = (totalGPUEndToDisplaySeconds - previous.totalGPUEndToDisplaySeconds) * scale
                }
            }
            #endif
            if vsyncPhaseSamples > previous.vsyncPhaseSamples, totalVsyncPhaseUs >= previous.totalVsyncPhaseUs {
                let count = vsyncPhaseSamples - previous.vsyncPhaseSamples
                result.meanVsyncPhaseMs = Double(totalVsyncPhaseUs - previous.totalVsyncPhaseUs) / Double(count) / 1_000.0
            }
            return result
        }
    }

    #if DEBUG
    // One cell per command, shared by completion and actual presentation only.
    private final class GPUTimingCell: @unchecked Sendable {
        private let lock = NSLock()
        private var gpu: (Double, Double)?
        private var presentation: Double?
        private var presentCall: Double?
        private var reported = false
        let request: Double
        let onMatch: (Double, Double, Double, Double?) -> Void

        init(request: Double, onMatch: @escaping (Double, Double, Double, Double?) -> Void) {
            self.request = request
            self.onMatch = onMatch
        }

        func complete(start: Double, end: Double) {
            update(gpu: (start, end), presentation: nil)
        }

        func presented(_ time: Double) { update(gpu: nil, presentation: time) }

        func callingPresent(at time: Double) {
            lock.withLock { presentCall = time }
        }

        private func update(gpu nextGPU: (Double, Double)?, presentation nextPresentation: Double?) {
            lock.lock()
            if let nextGPU { gpu = nextGPU }
            if let nextPresentation { presentation = nextPresentation }
            var sample: (Double, Double, Double, Double?)?
            if !reported, let (start, end) = gpu, let display = presentation {
                reported = true
                // All timestamps are system uptime seconds. Reject unavailable,
                // unordered, or implausibly separated clocks rather than clamp.
                if request.isFinite, start.isFinite, end.isFinite, display.isFinite,
                   request > 0, start >= request, end >= start, display >= end,
                   display - request < 10 {
                    sample = (start, end, display, presentCall)
                }
            }
            lock.unlock()
            if let sample { onMatch(sample.0, sample.1, sample.2, sample.3) }
        }
    }
    #endif

    private struct SubmissionKey: Equatable {
        let generation: UUID
        let frameID: UInt64
        let viewID: ObjectIdentifier
        let viewport: VideoViewport
        let canvas: CGSize
    }

    private struct Frame {
        let id: UInt64
        let readyTime: CFTimeInterval
        let pixels: CVPixelBuffer
        let size: CGSize
        let content: FrameContent
    }

    private struct Plane {
        let image: CVMetalTexture
        let texture: MTLTexture
    }

    private struct NV12Conversion {
        let red: SIMD4<Float>
        let green: SIMD4<Float>
        let blue: SIMD4<Float>
        let chromaUV: SIMD4<Float>

        init(matrix: String, fullRange: Bool, chromaUV: SIMD4<Float>) throws {
            let kr: Float
            let kb: Float
            if matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) {
                (kr, kb) = (0.299, 0.114)
            } else if matrix == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) {
                (kr, kb) = (0.2126, 0.0722)
            } else if matrix == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) {
                (kr, kb) = (0.2627, 0.0593)
            } else {
                throw TextureFailure()
            }
            let kg = 1 - kr - kb
            let rCr = 2 * (1 - kr)
            let bCb = 2 * (1 - kb)
            let gCb = -kb * bCb / kg
            let gCr = -kr * rCr / kg
            let yScale: Float = fullRange ? 1 : 255.0 / 219
            let yBias: Float = fullRange ? 0 : -16.0 / 219
            let cScale: Float = fullRange ? 1 : 255.0 / 224
            let cBias: Float = fullRange ? -128.0 / 255 : -128.0 / 224
            red = SIMD4(yScale, 0, rCr * cScale, yBias + rCr * cBias)
            green = SIMD4(yScale, gCb * cScale, gCr * cScale, yBias + (gCb + gCr) * cBias)
            blue = SIMD4(yScale, bCb * cScale, 0, yBias + bCb * cBias)
            self.chromaUV = chromaUV
        }
    }

    private enum FrameContent {
        case bgra(Plane)
        case nv12(luma: Plane, chroma: Plane, conversion: NV12Conversion)
    }

    private struct PresentedViewport {
        let frameID: UInt64
        let viewID: ObjectIdentifier
        let viewport: VideoViewport
        let canvas: CGSize
        let remote: CGSize
        let time: CFTimeInterval
    }

    private struct TextureFailure: LocalizedError {
        var errorDescription: String? { "Metal could not display the decoded video frame." }
    }

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let nv12Pipeline: MTLRenderPipelineState?
    private let directPipeline: MTLRenderPipelineState?
    private let nv12DirectPipeline: MTLRenderPipelineState?
    var supportsNV12: Bool { nv12Pipeline != nil }
    private let textureCache: CVMetalTextureCache
    private let textureCacheLock = NSLock()
    private let lock = NSLock()
    private var generation = UUID()
    private var onRenderFailure: (@MainActor () -> Void)?
    #if DEBUG && os(iOS)
    private var onScrollPresentation: ((CVPixelBuffer, UInt64) -> Void)?

    func setScrollPresentationObserver(generation: UUID, observer: ((CVPixelBuffer, UInt64) -> Void)?) {
        lock.withLock {
            guard self.generation == generation else { return }
            onScrollPresentation = observer
        }
    }

    var isScrollBenchmarkInputReady: Bool {
        lock.withLock {
            if Self.usesAVRenderer {
                return Self.allowsAVInput && avReadyViewport == viewport && avGeometry?.generation == generation
            }
            guard let presentedViewport, presentedViewport.viewport == viewport,
                  presentedViewport.canvas.width > 0, presentedViewport.canvas.height > 0,
                  presentedViewport.remote.width > 0, presentedViewport.remote.height > 0 else { return false }
            return true
        }
    }
    #endif
    private var statistics = Statistics()
    private var latestFrame: Frame?
    private var viewport = VideoViewport()
    private var presentedViewport: PresentedViewport?
    private var pendingSubmission: (key: SubmissionKey, submittedAt: CFTimeInterval)?
    #if os(iOS)
    static var usesAVRenderer: Bool {
        guard #available(iOS 17.4, *) else { return false }
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["EIGHTREMOTE_AV_RENDER"] {
            return override != "0"
        }
        #endif
        return ViewerRendererPreference.current == .av
    }
    static var usesMetalDisplayLink: Bool {
        guard !usesAVRenderer else { return false }
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if let flag = env["EIGHTREMOTE_METAL_DISPLAY_LINK"] { return flag == "1" }
        if env["EIGHTREMOTE_DRAW_ON_ARRIVAL"] == "1" || env["EIGHTREMOTE_METAL_DIRECT_MAIN_ARRIVAL"] == "1" {
            return false
        }
        #endif
        return ViewerRendererPreference.current == .metal
    }
    static var usesLateMetalLatch: Bool {
        guard usesMetalDisplayLink else { return false }
        #if DEBUG
        if let flag = ProcessInfo.processInfo.environment["EIGHTREMOTE_METAL_LATE_LATCH"] { return flag == "1" }
        return !usesMetalDeadlineFill
        #else
        return true
        #endif
    }
    static let metalLateLatchLeadSeconds: CFTimeInterval = {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["EIGHTREMOTE_METAL_LATE_LATCH_MARGIN_MS"],
           let ms = Double(raw), ms >= 1.0, ms <= 8.0 {
            return ms / 1000.0
        }
        #endif
        return 0.0044
    }()
    static var allowsAVInput: Bool {
        #if DEBUG
        return usesAVRenderer && ProcessInfo.processInfo.environment["EIGHTREMOTE_AV_INPUT"] != "0"
        #else
        return usesAVRenderer
        #endif
    }
    #if DEBUG
    static var runsAVCheck: Bool {
        allowsAVInput && ProcessInfo.processInfo.environment["EIGHTREMOTE_AV_CHECK"] == "1"
    }
    #endif
    static var drawsOnArrival: Bool {
        #if DEBUG
        return !usesAVRenderer && !usesMetalDisplayLink
            && ProcessInfo.processInfo.environment["EIGHTREMOTE_DRAW_ON_ARRIVAL"] != "0"
        #else
        return !usesAVRenderer && !usesMetalDisplayLink
        #endif
    }
    static var drawsInBackground: Bool {
        #if DEBUG
        return drawsOnArrival && ProcessInfo.processInfo.environment["EIGHTREMOTE_BACKGROUND_RENDER"] != "0"
        #else
        return drawsOnArrival
        #endif
    }
    static var usesDirectMainArrival: Bool {
        #if DEBUG
        return drawsOnArrival && !drawsInBackground
            && ProcessInfo.processInfo.environment["EIGHTREMOTE_METAL_DIRECT_MAIN_ARRIVAL"] == "1"
        #else
        return false
        #endif
    }

    private struct BackgroundTarget {
        let id = UUID()
        let layer: CAMetalLayer
        let viewID: ObjectIdentifier
        let size: CGSize
        let clearColor: MTLClearColor
        let displayRate: Int
    }
    private let backgroundQueue = DispatchQueue(label: "8Remote.viewer.render", qos: .userInteractive)
    private var backgroundTarget: BackgroundTarget?
    private var backgroundGPUReleased = false
    private struct AVFrame {
        let pixels: CVPixelBuffer
        let generation: UUID
        let ordinal: UInt64
    }
    private typealias AVOutput = (CVPixelBuffer, UUID, UInt64) -> Void
    private var avOutput: (id: ObjectIdentifier, generation: UUID, submit: AVOutput)?
    private var avBootstrap: AVFrame?
    private var avGeometry: (viewID: ObjectIdentifier, generation: UUID, remote: CGSize, canvas: CGSize)?
    private var avReadyViewport: VideoViewport?
    #if DEBUG
    private static let rendererCheckEnabled = ProcessInfo.processInfo.environment["EIGHTREMOTE_RENDERER_CHECK"] == "1"
    private var rendererCheckHold: (viewID: ObjectIdentifier, generation: UUID, deadline: CFTimeInterval)?
    private var rendererCheckFailureView: ObjectIdentifier?
    private var rendererCheckFailures = 0
    private var rendererCheckRetries = 0
    #endif
    private weak var arrivalView: MTKView?
    private var arrivalRevision: UInt64 = 0
    private var arrivalDrawScheduled = false
    private var arrivalAcquisitionFailure: (key: SubmissionKey, failedAt: CFTimeInterval)?
    private var arrivalRetryTimer: DispatchSourceTimer?
    private var arrivalRetryToken: UUID?
    private var arrivalRetry: (key: SubmissionKey, attempts: Int, lastAttempt: CFTimeInterval)?
    #if DEBUG
    private var metalDeadlineWake: (viewID: ObjectIdentifier, callback: @MainActor () -> Void)?
    private var metalDeadlineWakeScheduled = false
    #endif
    #endif
    #if DEBUG
    private let skipPendingRedraw = ProcessInfo.processInfo.environment["EIGHTREMOTE_SKIP_PENDING_REDRAW"] == "1"
    #else
    private let skipPendingRedraw = false
    #endif
    private var lastPresentedFrameID: UInt64 = 0
    private var lastTextureReadyTime: CFTimeInterval?
    private var lastDecodeCompletedUptime: UInt64?
    private var lastDecodedPacketTimestampUs: UInt64?
    /// The shortest time from the Host's timestamp to a decoded picture here. The two clocks start at different
    /// moments, so only the difference from it means anything: how much later than the quickest one a picture is.
    private var quickestTransitNs: Int64?
    #if DEBUG
    private var lastSuccessfulDecodeUptime: UInt64?
    #endif
    private var lastUniquePresentationTime: CFTimeInterval?
    private var lastVsyncTargetSeconds: CFTimeInterval = 0
    private var lastVsyncPeriodSeconds: CFTimeInterval = 0
    let gpuInflightLimit: Int
    private let availableGPU: DispatchSemaphore
    #if DEBUG
    private var gpuCommandsInFlight = 0
    #endif

    init?(_ device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let device, let queue = device.makeCommandQueue() else { return nil }
        let shader = """
        #include <metal_stdlib>
        using namespace metal;
        struct Vertex { float4 position [[position]]; float2 uv; };
        vertex Vertex videoVertex(uint index [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
            const float2 uv[] = {{0,0}, {0,1}, {1,0}, {1,1}};
            const float2 position = rect.xy + uv[index] * rect.zw;
            return { float4(position * float2(2,-2) + float2(-1,1), 0, 1), uv[index] };
        }
        static inline half4 sampleMitchell5RGB(texture2d<half> tex, float2 uv) {
            constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
            const float2 texSize = float2(tex.get_width(), tex.get_height());
            const float2 invTexSize = 1.0 / texSize;
            const float2 samplePos = uv * texSize;
            const float2 texPos1 = floor(samplePos - 0.5) + 0.5;
            const float2 f = samplePos - texPos1;
            const float2 f2 = f * f;
            const float2 f3 = f2 * f;
            const float2 g = 1.0 - f;
            const float2 g2 = g * g;
            const float2 g3 = g2 * g;
            const float2 w1 = (7.0 / 6.0) * f3 - 2.0 * f2 + (8.0 / 9.0);
            const float2 w2 = (7.0 / 6.0) * g3 - 2.0 * g2 + (8.0 / 9.0);
            const float2 d0 = 1.0 + f;
            const float2 w0 = (-7.0 / 18.0) * (d0 * d0 * d0) + 2.0 * (d0 * d0) - (10.0 / 3.0) * d0 + (16.0 / 9.0);
            const float2 d3 = 2.0 - f;
            const float2 w3 = (-7.0 / 18.0) * (d3 * d3 * d3) + 2.0 * (d3 * d3) - (10.0 / 3.0) * d3 + (16.0 / 9.0);
            const float2 w12 = w1 + w2;
            const float2 offset12 = w2 / max(w12, float2(1e-5));
            const float2 texPos0 = (texPos1 - 1.0) * invTexSize;
            const float2 texPos3 = (texPos1 + 2.0) * invTexSize;
            const float2 texPos12 = (texPos1 + offset12) * invTexSize;

            half4 cTop    = tex.sample(linearSampler, float2(texPos12.x, texPos0.y));
            half4 cLeft   = tex.sample(linearSampler, float2(texPos0.x,  texPos12.y));
            half4 cCenter = tex.sample(linearSampler, float2(texPos12.x, texPos12.y));
            half4 cRight  = tex.sample(linearSampler, float2(texPos3.x,  texPos12.y));
            half4 cBottom = tex.sample(linearSampler, float2(texPos12.x, texPos3.y));

            half wtTop    = half(w12.x * w0.y);
            half wtLeft   = half(w0.x  * w12.y);
            half wtCenter = half(w12.x * w12.y);
            half wtRight  = half(w3.x  * w12.y);
            half wtBottom = half(w12.x * w3.y);
            half wSum = wtTop + wtLeft + wtCenter + wtRight + wtBottom;
            half4 accum = cTop * wtTop + cLeft * wtLeft + cCenter * wtCenter + cRight * wtRight + cBottom * wtBottom;
            return saturate(accum / max(wSum, half(1e-4)));
        }
        static inline half sampleMitchell5Luma(texture2d<half> tex, float2 uv) {
            constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
            const float2 texSize = float2(tex.get_width(), tex.get_height());
            const float2 invTexSize = 1.0 / texSize;
            const float2 samplePos = uv * texSize;
            const float2 texPos1 = floor(samplePos - 0.5) + 0.5;
            const float2 f = samplePos - texPos1;
            const float2 f2 = f * f;
            const float2 f3 = f2 * f;
            const float2 g = 1.0 - f;
            const float2 g2 = g * g;
            const float2 g3 = g2 * g;
            const float2 w1 = (7.0 / 6.0) * f3 - 2.0 * f2 + (8.0 / 9.0);
            const float2 w2 = (7.0 / 6.0) * g3 - 2.0 * g2 + (8.0 / 9.0);
            const float2 d0 = 1.0 + f;
            const float2 w0 = (-7.0 / 18.0) * (d0 * d0 * d0) + 2.0 * (d0 * d0) - (10.0 / 3.0) * d0 + (16.0 / 9.0);
            const float2 d3 = 2.0 - f;
            const float2 w3 = (-7.0 / 18.0) * (d3 * d3 * d3) + 2.0 * (d3 * d3) - (10.0 / 3.0) * d3 + (16.0 / 9.0);
            const float2 w12 = w1 + w2;
            const float2 offset12 = w2 / max(w12, float2(1e-5));
            const float2 texPos0 = (texPos1 - 1.0) * invTexSize;
            const float2 texPos3 = (texPos1 + 2.0) * invTexSize;
            const float2 texPos12 = (texPos1 + offset12) * invTexSize;

            half cTop    = tex.sample(linearSampler, float2(texPos12.x, texPos0.y)).r;
            half cLeft   = tex.sample(linearSampler, float2(texPos0.x,  texPos12.y)).r;
            half cCenter = tex.sample(linearSampler, float2(texPos12.x, texPos12.y)).r;
            half cRight  = tex.sample(linearSampler, float2(texPos3.x,  texPos12.y)).r;
            half cBottom = tex.sample(linearSampler, float2(texPos12.x, texPos3.y)).r;

            half wtTop    = half(w12.x * w0.y);
            half wtLeft   = half(w0.x  * w12.y);
            half wtCenter = half(w12.x * w12.y);
            half wtRight  = half(w3.x  * w12.y);
            half wtBottom = half(w12.x * w3.y);
            half wSum = wtTop + wtLeft + wtCenter + wtRight + wtBottom;
            half accum = cTop * wtTop + cLeft * wtLeft + cCenter * wtCenter + cRight * wtRight + cBottom * wtBottom;
            return saturate(accum / max(wSum, half(1e-4)));
        }
        fragment half4 videoFragment(Vertex samplePoint [[stage_in]], texture2d<half> video [[texture(0)]]) {
            return half4(sampleMitchell5RGB(video, samplePoint.uv).rgb, half(1));
        }
        fragment half4 videoDirectFragment(Vertex samplePoint [[stage_in]], texture2d<half> video [[texture(0)]]) {
            constexpr sampler directSampler(filter::nearest, address::clamp_to_edge);
            return half4(video.sample(directSampler, samplePoint.uv).rgb, half(1));
        }
        struct ColorConversion { float4 red; float4 green; float4 blue; float4 chromaUV; };
        fragment float4 nv12Fragment(
            Vertex samplePoint [[stage_in]], texture2d<half> luma [[texture(0)]],
            texture2d<float> chroma [[texture(1)]], constant ColorConversion &conversion [[buffer(0)]]
        ) {
            constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
            const float y = float(sampleMitchell5Luma(luma, samplePoint.uv));
            const float2 chromaPoint = samplePoint.uv * conversion.chromaUV.xy + conversion.chromaUV.zw;
            const float2 cbcr = chroma.sample(linearSampler, chromaPoint).rg;
            const float4 sample = float4(y, cbcr, 1);
            return float4(saturate(float3(dot(conversion.red, sample), dot(conversion.green, sample),
                                         dot(conversion.blue, sample))), 1);
        }
        fragment float4 nv12DirectFragment(
            Vertex samplePoint [[stage_in]], texture2d<half> luma [[texture(0)]],
            texture2d<float> chroma [[texture(1)]], constant ColorConversion &conversion [[buffer(0)]]
        ) {
            constexpr sampler directSampler(filter::nearest, address::clamp_to_edge);
            constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
            const float y = float(luma.sample(directSampler, samplePoint.uv).r);
            const float2 chromaPoint = samplePoint.uv * conversion.chromaUV.xy + conversion.chromaUV.zw;
            const float2 cbcr = chroma.sample(linearSampler, chromaPoint).rg;
            const float4 sample = float4(y, cbcr, 1);
            return float4(saturate(float3(dot(conversion.red, sample), dot(conversion.green, sample),
                                         dot(conversion.blue, sample))), 1);
        }
        """
        guard let library = try? device.makeLibrary(source: shader, options: nil) else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "videoVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "videoFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        descriptor.fragmentFunction = library.makeFunction(name: "nv12Fragment")
        let nv12Pipeline = try? device.makeRenderPipelineState(descriptor: descriptor)
        descriptor.fragmentFunction = library.makeFunction(name: "videoDirectFragment")
        let directPipeline = try? device.makeRenderPipelineState(descriptor: descriptor)
        descriptor.fragmentFunction = library.makeFunction(name: "nv12DirectFragment")
        let nv12DirectPipeline = try? device.makeRenderPipelineState(descriptor: descriptor)
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else { return nil }
        self.device = device
        self.commandQueue = queue
        self.pipeline = pipeline
        self.nv12Pipeline = nv12Pipeline
        self.directPipeline = directPipeline
        self.nv12DirectPipeline = nv12DirectPipeline
        self.textureCache = cache
        #if os(iOS)
        #if DEBUG
        let gpuLimit: Int
        switch ProcessInfo.processInfo.environment["EIGHTREMOTE_GPU_INFLIGHT"] {
        case "1": gpuLimit = 1
        case "4": gpuLimit = 4
        default: gpuLimit = 2
        }
        #else
        let gpuLimit = 2
        #endif
        #elseif DEBUG
        let gpuLimit = ProcessInfo.processInfo.environment["EIGHTREMOTE_GPU_INFLIGHT"] == "2" ? 2 : 1
        #else
        let gpuLimit = 1
        #endif
        self.gpuInflightLimit = gpuLimit
        self.availableGPU = DispatchSemaphore(value: gpuLimit)
        super.init()
        self.statistics.gpuInflightLimit = gpuLimit
    }

    func reset(to generation: UUID, onRenderFailure: (@MainActor () -> Void)? = nil) {
        lock.withLock {
            self.generation = generation
            self.onRenderFailure = onRenderFailure
            #if DEBUG && os(iOS)
            onScrollPresentation = nil
            metalDeadlineWake = nil
            #endif
            latestFrame = nil
            viewport = VideoViewport()
            presentedViewport = nil
            pendingSubmission = nil
            #if os(iOS)
            stopArrivalRetry()
            avGeometry = nil
            avReadyViewport = nil
            avBootstrap = nil
            #if DEBUG
            rendererCheckFailureView = nil
            rendererCheckHold = nil
            rendererCheckFailures = 0
            rendererCheckRetries = 0
            #endif
            #endif
            lastPresentedFrameID = 0
            lastUniquePresentationTime = nil
            lastVsyncTargetSeconds = 0
            lastVsyncPeriodSeconds = 0
            lastTextureReadyTime = nil
            lastDecodeCompletedUptime = nil
            lastDecodedPacketTimestampUs = nil
            quickestTransitNs = nil
            #if DEBUG
            lastSuccessfulDecodeUptime = nil
            #endif
            statistics = Statistics(gpuInflightLimit: gpuInflightLimit)
        }
        textureCacheLock.withLock {
            CVMetalTextureCacheFlush(textureCache, 0)
        }
    }

    func recordEncodedBytes(_ count: Int, generation: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == self.generation else { return false }
        statistics.encodedBytes += UInt64(count)
        return true
    }

    func recordDecoderFormat(_ metadata: VideoDecoder.FormatMetadata, generation: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard generation == self.generation else { return }
        statistics.decoderFormat = metadata
    }

    func recordDisplayVsync(targetTimestamp: CFTimeInterval, duration: CFTimeInterval) {
        guard targetTimestamp.isFinite, targetTimestamp > 0,
              duration.isFinite, (0.003...0.05).contains(duration) else { return }
        lock.withLock {
            lastVsyncTargetSeconds = targetTimestamp
            lastVsyncPeriodSeconds = duration
        }
    }

    func currentArrivalToVsyncUs(at now: CFTimeInterval = CACurrentMediaTime()) -> (arrivalToVsyncUs: UInt32, periodUs: UInt32)? {
        let state = lock.withLock { () -> (CFTimeInterval, CFTimeInterval)? in
            guard lastVsyncTargetSeconds > 0, (0.003...0.05).contains(lastVsyncPeriodSeconds) else { return nil }
            return (lastVsyncTargetSeconds, lastVsyncPeriodSeconds)
        }
        guard let (target, period) = state, now.isFinite, abs(now - target) < 0.25 else { return nil }
        let rawRem = (target - now).truncatingRemainder(dividingBy: period)
        let rem = rawRem < 0 ? rawRem + period : rawRem
        let periodUs = UInt32(max(3000, min(50000, Int((period * 1_000_000.0).rounded()))))
        let remUs = UInt32(max(0, min(Int(periodUs - 1), Int((rem * 1_000_000.0).rounded()))))
        return (remUs, periodUs)
    }

    func recordVsyncPhase(arrivalToVsyncUs: UInt32, generation: UUID) {
        lock.withLock {
            guard generation == self.generation else { return }
            statistics.vsyncPhaseSamples &+= 1
            statistics.totalVsyncPhaseUs &+= UInt64(arrivalToVsyncUs)
        }
    }

    /// `dueSince` is when the first datagram after the last picture came. When pictures were lost it is earlier than
    /// this one's own, and the picture has stood since then.
    @discardableResult
    func recordDecodeDuration(startedAt: UInt64, completedAt: UInt64, packetTimestampUs: UInt64? = nil,
                              dueSince: UInt64 = 0, generation: UUID) -> Bool {
        let nanoseconds = completedAt - startedAt
        lock.lock()
        defer { lock.unlock() }
        guard generation == self.generation else { return false }
        statistics.timedDecodeCount += 1
        statistics.totalDecodeNanoseconds += nanoseconds
        statistics.maximumDecodeNanoseconds = max(statistics.maximumDecodeNanoseconds, nanoseconds)
        var wallGapNs: UInt64?
        if let previous = lastDecodeCompletedUptime, completedAt >= previous {
            let gap = completedAt - previous
            wallGapNs = gap
            if gap > 40_000_000 { statistics.decodeGapsOver40Ms += 1 }
            statistics.maximumDecodeGapNanoseconds = max(statistics.maximumDecodeGapNanoseconds, gap)
        }
        lastDecodeCompletedUptime = completedAt
        var late = dueSince > 0 && completedAt > dueSince ? completedAt - dueSince : 0
        defer {
            if late > 40_000_000 { statistics.latePicturesOver40Ms += 1 }
            statistics.maximumLateNanoseconds = max(statistics.maximumLateNanoseconds, late)
        }
        if let ts = packetTimestampUs {
            let transit = Int64(bitPattern: completedAt &- ts &* 1_000)
            if let prev = lastDecodedPacketTimestampUs, ts >= prev {
                let srcGapUs = ts - prev
                statistics.maximumSourceGapUs = max(statistics.maximumSourceGapUs, srcGapUs)
                // A Host that repeats its last picture stamps it 1 µs later. That picture is not new, and so not late.
                if let wallGapNs, srcGapUs > 100, srcGapUs <= 60_000_000 {
                    let srcGapNs = srcGapUs * 1_000
                    let transitDelta = wallGapNs > srcGapNs ? (wallGapNs - srcGapNs) : 0
                    statistics.maximumTransitDeltaNanoseconds = max(statistics.maximumTransitDeltaNanoseconds, transitDelta)
                    // Two clocks drift apart by up to 0.1 ms in a second.
                    let quickest = (quickestTransitNs ?? transit) &+ Int64(clamping: wallGapNs / 10_000)
                    quickestTransitNs = min(quickest, transit)
                    if transit > quickest { late = max(late, UInt64(bitPattern: transit &- quickest)) }
                }
            } else {
                quickestTransitNs = transit
            }
            lastDecodedPacketTimestampUs = ts
        }
        #if DEBUG
        if Self.collectsDiagnostics {
            if let previous = lastSuccessfulDecodeUptime, completedAt >= previous {
                let gap = completedAt - previous
                if gap > 25_000_000 { statistics.decodedCompletionGaps += 1 }
                statistics.maximumDecodedCompletionGapNanoseconds = max(statistics.maximumDecodedCompletionGapNanoseconds, gap)
            }
            lastSuccessfulDecodeUptime = completedAt
            let previous = statistics.timingMaxima.decodeNanoseconds
            statistics.timingMaxima.decodeNanoseconds = max(previous, nanoseconds)
        }
        #endif
        return true
    }

    #if DEBUG
    func recordDecodedACKLocalSend(_ nanoseconds: UInt64, generation: UUID) {
        lock.withLock {
            guard generation == self.generation else { return }
            let previous = statistics.timingMaxima.decodedACKLocalSendNanoseconds
            statistics.timingMaxima.decodedACKLocalSendNanoseconds = max(previous, nanoseconds)
        }
    }

    func recordVideoReceiveTiming(_ timing: SecureChannel.VideoReceiveTiming, generation: UUID) {
        lock.withLock {
            guard generation == self.generation else { return }
            let previous = statistics.timingMaxima
            statistics.timingMaxima.headerReadNanoseconds = max(previous.headerReadNanoseconds, timing.headerNanoseconds)
            statistics.timingMaxima.bodyReadNanoseconds = max(previous.bodyReadNanoseconds, timing.bodyNanoseconds)
            statistics.timingMaxima.decryptNanoseconds = max(previous.decryptNanoseconds, timing.decryptNanoseconds)
        }
    }
    #endif

    #if os(iOS)
    func isCurrentAVOutput(_ generation: UUID, viewID: ObjectIdentifier) -> Bool {
        lock.withLock {
            self.generation == generation && avOutput?.generation == generation && avOutput?.id == viewID
        }
    }

    @MainActor
    func reportAVFailure(generation: UUID, viewID: ObjectIdentifier) {
        let failure: (@MainActor () -> Void)? = lock.withLock {
            guard self.generation == generation, avOutput?.generation == generation,
                  avOutput?.id == viewID else { return nil }
            return onRenderFailure
        }
        failure?()
    }

    func setAVOutput(for id: ObjectIdentifier, submit: ((CVPixelBuffer, UUID, UInt64) -> Void)?) {
        let bootstrap: AVFrame? = lock.withLock {
            if let submit {
                avOutput = (id, generation, submit)
                avGeometry = nil
                avReadyViewport = nil
                let frame = avBootstrap
                avBootstrap = nil
                guard let frame, frame.generation == generation else { return nil }
                return frame
            }
            guard let output = avOutput, output.id == id else { return nil }
            avOutput = nil
            avGeometry = nil
            avReadyViewport = nil
            if avBootstrap?.generation == output.generation { avBootstrap = nil }
            return nil
        }
        // The receiver compares ordinals, so a newer concurrent submission
        // can win before this bootstrap callback without being overwritten.
        if let bootstrap { submit?(bootstrap.pixels, bootstrap.generation, bootstrap.ordinal) }
    }

    var isAVInputReady: Bool {
        lock.withLock {
            Self.allowsAVInput && avReadyViewport == viewport && avGeometry?.generation == generation
        }
    }

    func updateAVGeometry(viewID: ObjectIdentifier, generation: UUID, remote: CGSize,
                          canvas: CGSize) -> VideoViewport? {
        lock.withLock {
            guard Self.allowsAVInput, self.generation == generation,
                  avOutput?.generation == generation, avOutput?.id == viewID,
                  remote.width > 0, remote.height > 0, canvas.width > 0, canvas.height > 0 else { return nil }
            if avGeometry?.remote != remote || avGeometry?.canvas != canvas { avReadyViewport = nil }
            avGeometry = (viewID, generation, remote, canvas)
            return viewport
        }
    }

    func setAVGeometryReady(_ ready: VideoViewport?, viewID: ObjectIdentifier, generation: UUID) {
        lock.withLock {
            guard self.generation == generation, avGeometry?.generation == generation,
                  avGeometry?.viewID == viewID, avOutput?.generation == generation,
                  avOutput?.id == viewID else { return }
            avReadyViewport = ready == viewport ? ready : nil
        }
    }
    #endif

    func submit(_ pixels: CVPixelBuffer, generation: UUID) throws {
        let width = CVPixelBufferGetWidth(pixels)
        let height = CVPixelBufferGetHeight(pixels)
        #if os(iOS)
        if Self.usesAVRenderer {
            let delivery: (AVOutput, UInt64)? = lock.withLock {
                guard generation == self.generation else { return nil }
                statistics.width = width
                statistics.height = height
                statistics.frames += 1
                if CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                    CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
                    statistics.nv12Frames += 1
                }
                let ordinal = statistics.frames
                if let output = avOutput, output.generation == generation { return (output.submit, ordinal) }
                avBootstrap = AVFrame(pixels: pixels, generation: generation, ordinal: ordinal)
                return nil
            }
            if let (output, ordinal) = delivery { output(pixels, generation, ordinal) }
            return
        }
        #endif
        let content = try makeFrameContent(pixels, width: width, height: height)

        lock.lock()
        defer { lock.unlock() }
        guard generation == self.generation else { return }
        statistics.width = width
        statistics.height = height
        statistics.frames += 1
        if case .nv12 = content { statistics.nv12Frames += 1 }
        let readyTime = CACurrentMediaTime()
        if let previous = lastTextureReadyTime {
            let gap = readyTime - previous
            if gap > 0.025 { statistics.decodedTextureGaps += 1 }
            statistics.maximumDecodedTextureGapSeconds = max(statistics.maximumDecodedTextureGapSeconds, gap)
        }
        lastTextureReadyTime = readyTime
        #if DEBUG && os(iOS)
        if let hold = rendererCheckHold {
            if hold.generation == generation, readyTime < hold.deadline { return }
            rendererCheckHold = nil
        }
        #endif
        latestFrame = Frame(id: statistics.frames, readyTime: readyTime, pixels: pixels,
                            size: CGSize(width: width, height: height), content: content)
        #if os(iOS)
        arrivalContentChanged()
        #endif
    }

    private func makeFrameContent(_ pixels: CVPixelBuffer, width: Int, height: Int) throws -> FrameContent {
        textureCacheLock.lock()
        defer { textureCacheLock.unlock() }
        CVMetalTextureCacheFlush(textureCache, 0)
        let format = CVPixelBufferGetPixelFormatType(pixels)
        switch format {
        case kCVPixelFormatType_32BGRA:
            return .bgra(try makePlane(pixels, index: 0, format: .bgra8Unorm, width: width, height: height))
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            let fieldCount = CVBufferCopyAttachment(pixels, kCVImageBufferFieldCountKey, nil) as? Int ?? 1
            guard supportsNV12, CVPixelBufferGetPlaneCount(pixels) == 2, fieldCount == 1 else { throw TextureFailure() }
            let taggedMatrix = CVBufferCopyAttachment(pixels, kCVImageBufferYCbCrMatrixKey, nil) as? String
            // The native SDR stream is HD or larger. Use standard-definition coefficients only for untagged SD.
            let defaultMatrix = width >= 1280 || height >= 720
                ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4
            let tag = CVBufferCopyAttachment(pixels, kCVImageBufferChromaLocationTopFieldKey, nil) as? String
            // Raw buffers without a tag default to center. The H.264 decoder attaches the inferred left location.
            guard let offset = NV12ChromaLocation(tag: tag).offset else { throw TextureFailure() }
            let lumaWidth = CVPixelBufferGetWidthOfPlane(pixels, 0)
            let lumaHeight = CVPixelBufferGetHeightOfPlane(pixels, 0)
            let chromaWidth = CVPixelBufferGetWidthOfPlane(pixels, 1)
            let chromaHeight = CVPixelBufferGetHeightOfPlane(pixels, 1)
            guard chromaWidth > 0, chromaHeight > 0 else { throw TextureFailure() }

            // Chroma texture coordinates count two luma pixels per chroma sample, including odd visible dimensions.
            let blockWidth = Float(chromaWidth) * 2
            let blockHeight = Float(chromaHeight) * 2
            let chromaUV = SIMD4(Float(lumaWidth) / blockWidth, Float(lumaHeight) / blockHeight,
                                offset.x / blockWidth, offset.y / blockHeight)
            let conversion = try NV12Conversion(
                matrix: taggedMatrix ?? (defaultMatrix as String),
                fullRange: format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                chromaUV: chromaUV
            )
            let luma = try makePlane(pixels, index: 0, format: .r8Unorm, width: lumaWidth, height: lumaHeight)
            let chroma = try makePlane(pixels, index: 1, format: .rg8Unorm, width: chromaWidth, height: chromaHeight)
            return .nv12(luma: luma, chroma: chroma, conversion: conversion)
        default:
            throw TextureFailure()
        }
    }

    private func makePlane(_ pixels: CVPixelBuffer, index: Int, format: MTLPixelFormat,
                           width: Int, height: Int) throws -> Plane {
        var image: CVMetalTexture?
        let result = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixels, nil, format, width, height, index, &image
        )
        guard result == kCVReturnSuccess, let image, let texture = CVMetalTextureGetTexture(image) else {
            throw TextureFailure()
        }
        return Plane(image: image, texture: texture)
    }

    private func encode(_ content: FrameContent, rect: SIMD4<Float>, exact1to1: Bool = false, into encoder: MTLRenderCommandEncoder) {
        switch content {
        case .bgra(let plane):
            encoder.setRenderPipelineState((exact1to1 ? directPipeline : nil) ?? pipeline)
            encoder.setFragmentTexture(plane.texture, index: 0)
        case .nv12(let luma, let chroma, var conversion):
            guard let targetPipeline = (exact1to1 ? nv12DirectPipeline : nil) ?? nv12Pipeline else { return }
            encoder.setRenderPipelineState(targetPipeline)
            encoder.setFragmentTexture(luma.texture, index: 0)
            encoder.setFragmentTexture(chroma.texture, index: 1)
            encoder.setFragmentBytes(&conversion, length: MemoryLayout<NV12Conversion>.stride, index: 0)
        }
        var rect = rect
        encoder.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    /// Uses the same GPU conversion as the viewer, without a window or display surface.
    func renderFrameForTesting(_ pixels: CVPixelBuffer, to target: MTLTexture) throws {
        let content = try makeFrameContent(pixels, width: CVPixelBufferGetWidth(pixels),
                                           height: CVPixelBufferGetHeight(pixels))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        guard target.pixelFormat == .bgra8Unorm, let command = commandQueue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw TextureFailure() }
        encode(content, rect: SIMD4(0, 0, 1, 1), into: encoder)
        encoder.endEncoding()
        command.commit()
        withExtendedLifetime((pixels, content)) { command.waitUntilCompleted() }
        guard command.status == .completed else { throw TextureFailure() }
    }

    func snapshot(resetWindowMaximums: Bool = false) -> Statistics {
        lock.withLock {
            let current = statistics
            if resetWindowMaximums {
                statistics.maximumPresentationSeconds = 0
                statistics.maximumDecodedTextureGapSeconds = 0
                statistics.maximumDrawableAcquisitionSeconds = 0
                statistics.maximumPresentRequestToDisplaySeconds = 0
                statistics.maximumDecodeNanoseconds = 0
                statistics.maximumDecodeGapNanoseconds = 0
                statistics.maximumSourceGapUs = 0
                statistics.maximumTransitDeltaNanoseconds = 0
                statistics.maximumLateNanoseconds = 0
                #if DEBUG
                statistics.timingMaxima = NetworkTimingMaxima()
                statistics.maximumDecodedCompletionGapNanoseconds = 0
                #endif
            }
            return current
        }
    }

    func setZoom(_ zoom: Double, anchor: CGPoint) -> Double {
        lock.lock()
        defer { lock.unlock() }
        #if os(iOS)
        let previousViewport = viewport
        #endif
        let zoom = min(VideoViewport.maximumZoom, max(1, zoom))
        if zoom == 1 {
            viewport = VideoViewport()
        } else if let geometry = viewportGeometry() {
            let canvas = geometry.canvas
            viewport = viewport.zoomed(
                to: zoom, around: CGPoint(x: anchor.x * canvas.width, y: anchor.y * canvas.height),
                viewSize: canvas, remoteSize: geometry.remote
            )
        }
        #if os(iOS)
        if viewport != previousViewport { arrivalContentChanged() }
        #endif
        return viewport.zoom
    }

    var currentViewport: VideoViewport { lock.withLock { viewport } }

    func pan(by delta: CGPoint, in viewSize: CGSize) {
        lock.lock()
        defer { lock.unlock() }
        guard let geometry = viewportGeometry() else { return }
        let next = viewport.panned(by: delta, viewSize: viewSize, remoteSize: geometry.remote)
        guard next != viewport else { return }
        viewport = next
        #if os(iOS)
        arrivalContentChanged()
        #endif
    }

    // Caller holds lock. AV geometry is settled by the display-layer observer,
    // separately from Metal's actual presentation callbacks.
    private func viewportGeometry() -> (canvas: CGSize, remote: CGSize)? {
        #if os(iOS)
        if Self.usesAVRenderer {
            guard let avGeometry, avGeometry.generation == generation else { return nil }
            return (avGeometry.canvas, avGeometry.remote)
        }
        #endif
        if let presentedViewport { return (presentedViewport.canvas, presentedViewport.remote) }
        return nil
    }

    func normalized(_ point: CGPoint, in viewSize: CGSize, viewID: ObjectIdentifier) -> CGPoint? {
        lock.lock()
        defer { lock.unlock() }
        #if os(iOS)
        if Self.usesAVRenderer {
            guard Self.allowsAVInput, let avGeometry, avGeometry.generation == generation,
                  avGeometry.viewID == viewID, avReadyViewport == viewport,
                  avGeometry.canvas == viewSize else { return nil }
            return viewport.normalized(point, viewSize: viewSize, remoteSize: avGeometry.remote)
        }
        #endif
        guard let presentedViewport, presentedViewport.viewID == viewID,
              presentedViewport.viewport == viewport, viewSize.width > 0, viewSize.height > 0 else { return nil }
        let canvas = presentedViewport.canvas
        // During a resize, wait for a drawable rendered for the new aspect ratio.
        guard abs(canvas.width / canvas.height - viewSize.width / viewSize.height) < 0.01 else { return nil }
        return viewport.normalized(
            CGPoint(x: point.x * canvas.width / viewSize.width, y: point.y * canvas.height / viewSize.height),
            viewSize: canvas, remoteSize: presentedViewport.remote
        )
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        #if os(iOS)
        lock.withLock {
            if arrivalView === view { arrivalContentChanged() }
        }
        #endif
    }

    #if os(iOS)
    func setArrivalView(_ view: MTKView, attached: Bool) {
        guard Self.drawsOnArrival else { return }
        lock.withLock {
            if attached {
                arrivalView = view
                arrivalContentChanged()
            } else if arrivalView === view {
                arrivalView = nil
                backgroundTarget = nil
                #if DEBUG
                rendererCheckFailureView = nil
                rendererCheckHold = nil
                #endif
                stopArrivalRetry()
            }
        }
    }

    @MainActor
    func updateBackgroundTarget(for view: MTKView) {
        guard Self.drawsInBackground, view.window != nil, let layer = view.layer as? CAMetalLayer else { return }
        let viewID = ObjectIdentifier(view)
        let size = view.drawableSize
        guard size.width > 0, size.height > 0 else { return }
        let next = BackgroundTarget(layer: layer, viewID: viewID, size: size,
                                    clearColor: view.clearColor, displayRate: view.preferredFramesPerSecond)
        guard lock.withLock({ arrivalView === view }) else { return }
        // Direct layer acquisition bypasses MTKView.draw(), where MetalKit may
        // apply a pending manual drawable resize. Keep the backing layer in sync on main.
        if layer.drawableSize != size { layer.drawableSize = size }
        lock.withLock {
            guard arrivalView === view else { return }
            if let current = backgroundTarget,
               current.viewID == next.viewID, current.layer === next.layer, current.size == next.size,
               current.displayRate == next.displayRate, current.clearColor.red == next.clearColor.red,
               current.clearColor.green == next.clearColor.green, current.clearColor.blue == next.clearColor.blue,
               current.clearColor.alpha == next.clearColor.alpha { return }
            backgroundTarget = next
            pendingSubmission = nil
            stopArrivalRetry()
            arrivalContentChanged()
        }
    }

    #if DEBUG
    struct RendererCheckSnapshot {
        let generation: UUID
        let latestFrameID: UInt64
        let presentedFrameID: UInt64
        let presentationTime: CFTimeInterval
        let viewport: VideoViewport
        let canvas: CGSize
        let remote: CGSize
        let acquisitionFailures: Int
        let retries: Int
    }

    func rendererCheckSnapshot(for viewID: ObjectIdentifier) -> RendererCheckSnapshot? {
        lock.withLock {
            guard let frame = latestFrame, let presented = presentedViewport,
                  presented.viewID == viewID else { return nil }
            return RendererCheckSnapshot(
                generation: generation, latestFrameID: frame.id, presentedFrameID: presented.frameID,
                presentationTime: presented.time, viewport: presented.viewport, canvas: presented.canvas,
                remote: presented.remote, acquisitionFailures: rendererCheckFailures, retries: rendererCheckRetries
            )
        }
    }

    // Freeze the current real decoded texture only after this view has presented
    // video. Decode/submission accounting and the normal ACK path continue.
    func holdRendererCheckFrame(for viewID: ObjectIdentifier) -> UInt64? {
        guard Self.rendererCheckEnabled else { return nil }
        return lock.withLock {
            guard rendererCheckHold == nil, backgroundTarget?.viewID == viewID,
                  presentedViewport?.viewID == viewID, let frame = latestFrame else { return nil }
            let deadline = CACurrentMediaTime() + 20
            let heldGeneration = generation
            rendererCheckHold = (viewID, heldGeneration, deadline)
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self else { return }
                self.lock.withLock {
                    guard let hold = self.rendererCheckHold, hold.viewID == viewID,
                          hold.generation == heldGeneration, hold.deadline == deadline else { return }
                    self.rendererCheckHold = nil
                }
            }
            return frame.id
        }
    }

    func failNextRendererCheckAcquisition(for viewID: ObjectIdentifier) {
        guard Self.rendererCheckEnabled else { return }
        lock.withLock {
            guard backgroundTarget?.viewID == viewID, rendererCheckHold?.viewID == viewID else { return }
            rendererCheckFailureView = viewID
        }
    }

    func endRendererCheck(for viewID: ObjectIdentifier) {
        lock.withLock {
            if rendererCheckFailureView == viewID { rendererCheckFailureView = nil }
            if rendererCheckHold?.viewID == viewID { rendererCheckHold = nil }
        }
    }

    #endif

    private func runBackgroundDraw() {
        let (target, revision) = lock.withLock {
            backgroundGPUReleased = false
            return (backgroundTarget, arrivalRevision)
        }
        var drawnRevision = revision
        if let target {
            autoreleasepool {
                render(viewID: target.viewID, displayRate: target.displayRate, requestedSize: target.size,
                       backgroundTargetID: target.id,
                       didCommit: { drawnRevision = $0 }) {
                    #if DEBUG
                    let injectFailure = lock.withLock {
                        guard backgroundTarget?.id == target.id, rendererCheckFailureView == target.viewID else {
                            return false
                        }
                        rendererCheckFailureView = nil
                        rendererCheckFailures += 1
                        return true
                    }
                    if injectFailure { return nil }
                    #endif
                    guard let drawable = target.layer.nextDrawable() else { return nil }
                    return (Self.makeRenderPass(for: drawable, clearColor: target.clearColor), drawable)
                }
            }
        }
        lock.withLock {
            arrivalDrawScheduled = false
            if arrivalRevision != drawnRevision || backgroundGPUReleased { scheduleArrivalDraw() }
        }
    }

    // Caller holds lock. Revisions include viewport changes and resize as well as new textures.
    private func arrivalContentChanged() {
        #if DEBUG
        scheduleMetalDeadlineWake()
        #endif
        guard Self.drawsOnArrival else { return }
        arrivalRevision &+= 1
        scheduleArrivalDraw()
    }

    #if DEBUG
    var metalDeadlineGeneration: UUID { lock.withLock { generation } }

    @MainActor
    func setMetalDeadlineWake(for view: MTKView, wake: (@MainActor () -> Void)?) {
        guard Self.usesMetalDeadlineFill else { return }
        let id = ObjectIdentifier(view)
        lock.withLock {
            if let wake {
                metalDeadlineWake = (id, wake)
                // Close the race between trying a drawable and arming the wait.
                scheduleMetalDeadlineWake()
            } else if metalDeadlineWake?.viewID == id {
                metalDeadlineWake = nil
            }
        }
    }

    // Caller holds lock. At most one main task is pending, with no retained frame.
    private func scheduleMetalDeadlineWake() {
        guard metalDeadlineWake != nil, !metalDeadlineWakeScheduled else { return }
        metalDeadlineWakeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let wake = self.lock.withLock {
                self.metalDeadlineWakeScheduled = false
                return self.metalDeadlineWake?.callback
            }
            wake?()
        }
    }
    #endif

    private func scheduleArrivalDraw() {
        guard !arrivalDrawScheduled, arrivalView != nil, latestFrame != nil else { return }
        if Self.drawsInBackground {
            guard backgroundTarget != nil else { return }
            arrivalDrawScheduled = true
            backgroundQueue.async { [weak self] in self?.runBackgroundDraw() }
            return
        }
        arrivalDrawScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            #if DEBUG
            if Self.usesDirectMainArrival {
                self.runDirectMainArrivalDraw()
                return
            }
            #endif
            let view = self.lock.withLock {
                self.arrivalDrawScheduled = false
                return self.arrivalView
            }
            guard let view, view.window != nil else { return }
            view.draw()
        }
    }

    #if DEBUG
    // Keep one main-queue request scheduled through acquisition and submission.
    // A frame arriving while acquisition waits is selected by render itself.
    private func runDirectMainArrivalDraw() {
        let (view, revision) = lock.withLock {
            backgroundGPUReleased = false
            return (arrivalView, arrivalRevision)
        }
        var drawnRevision = revision
        if let view, view.window != nil, let layer = view.layer as? CAMetalLayer {
            let size = view.drawableSize
            if layer.drawableSize != size { layer.drawableSize = size }
            autoreleasepool {
                render(viewID: ObjectIdentifier(view), displayRate: view.preferredFramesPerSecond,
                       requestedSize: size, backgroundTargetID: nil,
                       didCommit: { drawnRevision = $0 }) {
                    guard let drawable = layer.nextDrawable() else { return nil }
                    return (Self.makeRenderPass(for: drawable, clearColor: view.clearColor), drawable)
                }
            }
        }
        lock.withLock {
            arrivalDrawScheduled = false
            if arrivalRevision != drawnRevision || backgroundGPUReleased { scheduleArrivalDraw() }
        }
    }
    #endif

    // Caller holds lock. A single timer follows the current marker. New frames
    // reuse it instead of dispatching a delayed task for every submission.
    private func scheduleArrivalRetry(after delay: CFTimeInterval, period: CFTimeInterval) {
        guard arrivalRetryTimer == nil else { return }
        let token = UUID()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        arrivalRetryToken = token
        arrivalRetryTimer = timer
        timer.setEventHandler { [weak self] in
            self?.checkArrivalRetry(token: token, period: period)
        }
        timer.schedule(deadline: .now() + delay)
        timer.resume()
    }

    private func stopArrivalRetry() {
        arrivalRetryTimer?.cancel()
        arrivalRetryTimer = nil
        arrivalRetryToken = nil
        arrivalRetry = nil
        arrivalAcquisitionFailure = nil
    }

    private func checkArrivalRetry(token: UUID, period: CFTimeInterval) {
        lock.withLock {
            guard arrivalRetryToken == token else { return }
            arrivalRetryTimer?.cancel()
            arrivalRetryTimer = nil
            arrivalRetryToken = nil
            guard let view = arrivalView else { return }
            let marker = arrivalAcquisitionFailure.map { ($0.key, $0.failedAt) }
                ?? pendingSubmission.map { ($0.key, $0.submittedAt) }
            guard let (key, markedAt) = marker,
                  key.generation == generation, key.viewID == ObjectIdentifier(view),
                  key.frameID == latestFrame?.id, key.viewport == viewport else { return }

            let lastRetry = arrivalRetry.flatMap { $0.key == key ? $0 : nil }
            let attempts = lastRetry?.attempts ?? 0
            guard attempts < 2 else { return }
            let now = CACurrentMediaTime()
            let retryAge = now - max(markedAt, lastRetry?.lastAttempt ?? 0)
            guard retryAge >= period else {
                scheduleArrivalRetry(after: period - retryAge, period: period)
                return
            }

            // Try twice per submission key, even if a retry cannot acquire a
            // drawable. Afterwards only a normal arrival/layout event can draw.
            arrivalRetry = (key, attempts + 1, now)
            #if DEBUG
            if arrivalAcquisitionFailure?.key == key, rendererCheckFailures > 0 { rendererCheckRetries += 1 }
            #endif
            scheduleArrivalDraw()
            if attempts == 0 { scheduleArrivalRetry(after: period, period: period) }
        }
    }
    #endif

    func draw(in view: MTKView) {
        #if os(iOS)
        guard !Self.drawsInBackground, !Self.usesAVRenderer else { return }
        #endif
        render(viewID: ObjectIdentifier(view), displayRate: view.preferredFramesPerSecond,
               requestedSize: view.drawableSize, backgroundTargetID: nil) {
            guard let descriptor = view.currentRenderPassDescriptor, let drawable = view.currentDrawable else { return nil }
            return (descriptor, drawable)
        }
    }

    #if os(iOS)
    @MainActor @discardableResult
    func draw(in view: MTKView, update: CAMetalDisplayLink.Update, callbackTime: CFTimeInterval,
              filledAfterCallback: Bool = false) -> Bool {
        #if DEBUG
        let guardedDeadline = Self.usesMetalDeadlineFill
        if guardedDeadline {
            guard CACurrentMediaTime() + Self.metalDeadlineRenderMargin < update.targetTimestamp,
                  lock.withLock({ latestFrame != nil }) else { return false }
        }
        #else
        let guardedDeadline = false
        #endif
        let drawable = update.drawable
        let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        let target = RefreshTarget(callback: callbackTime, render: update.targetTimestamp,
                                   presentation: update.targetPresentationTimestamp,
                                   guardedDeadline: guardedDeadline, filledAfterCallback: filledAfterCallback)
        var submitted = false
        render(viewID: ObjectIdentifier(view), displayRate: view.preferredFramesPerSecond,
               requestedSize: size, backgroundTargetID: nil, refreshTarget: target, didCommit: { _ in submitted = true }) {
            (Self.makeRenderPass(for: drawable, clearColor: view.clearColor), drawable)
        }
        return submitted
    }
    #endif

    #if os(iOS)
    private static func makeRenderPass(for drawable: CAMetalDrawable, clearColor: MTLClearColor) -> MTLRenderPassDescriptor {
        let descriptor = MTLRenderPassDescriptor()
        let color = descriptor.colorAttachments[0]
        color?.texture = drawable.texture
        color?.loadAction = .clear
        color?.storeAction = .store
        color?.clearColor = clearColor
        return descriptor
    }
    #endif

    // Caller holds lock.
    private func isCurrentBackgroundTarget(_ id: UUID?) -> Bool {
        #if os(iOS)
        return id == nil || backgroundTarget?.id == id
        #else
        return true
        #endif
    }

    // The caller holds lock. Retry an unpresented image so an idle final frame
    // can still appear if its first drawable never makes it to the display.
    private func shouldSkipPending(_ key: SubmissionKey, retryAfter: CFTimeInterval) -> Bool {
        #if os(iOS)
        let skip = skipPendingRedraw || Self.drawsOnArrival || Self.usesMetalDisplayLink
        #else
        let skip = skipPendingRedraw
        #endif
        guard skip, let pendingSubmission, pendingSubmission.key == key,
              CACurrentMediaTime() - pendingSubmission.submittedAt < retryAfter else { return false }
        statistics.pendingRedrawSkips += 1
        return true
    }

    private func observePresentation(of drawable: CAMetalDrawable, key: SubmissionKey,
                                     remote: CGSize, readyTime: CFTimeInterval,
                                     selectionTime: CFTimeInterval, requestTime: CFTimeInterval,
                                     backgroundTargetID: UUID?, pixels: CVPixelBuffer?,
                                     onPresented: ((Double) -> Void)? = nil) {
        #if targetEnvironment(simulator)
        // Simulator drawables have no presented-time handler; this build exists only to look at the screens.
        _ = (drawable, key, remote, readyTime, selectionTime, requestTime, backgroundTargetID, pixels, onPresented)
        #else
        drawable.addPresentedHandler { [weak self] drawable in
            let time = drawable.presentedTime
            guard time > 0, let self else { return }
            onPresented?(time)
            #if DEBUG && os(iOS)
            var observation: (() -> Void)?
            #endif
            self.lock.lock()
            defer {
                self.lock.unlock()
                #if DEBUG && os(iOS)
                observation?()
                #endif
            }
            guard key.generation == self.generation, self.isCurrentBackgroundTarget(backgroundTargetID) else { return }
            if self.pendingSubmission?.key == key { self.pendingSubmission = nil }
            #if os(iOS)
            if self.arrivalAcquisitionFailure?.key == key { self.arrivalAcquisitionFailure = nil }
            #endif
            guard time > (self.presentedViewport?.time ?? 0) else {
                // Count equal timestamps too: neither can advance cadence safely.
                self.statistics.outOfOrderPresentationCallbacks += 1
                return
            }
            if key.frameID > self.lastPresentedFrameID {
                #if DEBUG && os(iOS)
                // The drawable identifies this exact submitted frame. Sampling is
                // bounded and runs after releasing the renderer lock, with no queue.
                // Both Core Animation seconds and Dispatch uptime use mach absolute time.
                if let pixels, let observer = self.onScrollPresentation,
                   time.isFinite, time < Double(UInt64.max) / 1_000_000_000 {
                    let presentedNs = UInt64(time * 1_000_000_000)
                    observation = { observer(pixels, presentedNs) }
                }
                #endif
                self.lastPresentedFrameID = key.frameID
                self.statistics.presentedFrames += 1
                let age = time - readyTime
                if age.isFinite, age >= 0 {
                    let selectionAge = max(0, selectionTime - readyTime)
                    let requestAge = max(0, time - requestTime)
                    self.statistics.timedPresentationCount += 1
                    self.statistics.totalPresentationSeconds += age
                    self.statistics.maximumPresentationSeconds = max(self.statistics.maximumPresentationSeconds, age)
                    self.statistics.totalFrameSelectionAgeSeconds += selectionAge
                    self.statistics.totalPresentRequestToDisplaySeconds += requestAge
                    self.statistics.maximumPresentRequestToDisplaySeconds = max(
                        self.statistics.maximumPresentRequestToDisplaySeconds, requestAge
                    )
                }
                if let previousTime = self.lastUniquePresentationTime, time - previousTime > 0.025 {
                    self.statistics.presentationGaps += 1
                }
                self.lastUniquePresentationTime = time
            }
            self.presentedViewport = PresentedViewport(
                frameID: key.frameID, viewID: key.viewID, viewport: key.viewport, canvas: key.canvas,
                remote: remote, time: time
            )
        }
        #endif
    }

    private func render(viewID: ObjectIdentifier, displayRate: Int, requestedSize: CGSize,
                        backgroundTargetID: UUID?, refreshTarget: RefreshTarget? = nil,
                        didCommit: ((UInt64) -> Void)? = nil,
                        acquire: () -> (MTLRenderPassDescriptor, CAMetalDrawable)?) {
        let drawStart = CACurrentMediaTime()
        let acquiredGPU = availableGPU.wait(timeout: .now()) == .success
        lock.lock()
        if backgroundTargetID != nil {
            statistics.backgroundDrawCalls += 1
        } else if refreshTarget != nil {
            statistics.metalDisplayLinkDrawCalls += 1
        } else {
            #if os(iOS)
            if Self.drawsOnArrival {
                statistics.arrivalDrawCalls += 1
            } else {
                statistics.mtkDrawCalls += 1
            }
            #else
            statistics.mtkDrawCalls += 1
            #endif
        }
        if !acquiredGPU { statistics.gpuBusySkips += 1 }
        let requestedGeneration = generation
        lock.unlock()
        guard acquiredGPU else { return }
        var committed = false
        defer { if !committed { availableGPU.signal() } }

        let retryAfter = 3.0 / Double(displayRate > 0 ? displayRate : 60)
        lock.lock()
        let needsDraw = latestFrame?.id != presentedViewport?.frameID
            || presentedViewport?.viewID != viewID
            || presentedViewport?.viewport != viewport
            || presentedViewport?.canvas != requestedSize
        let sameGeneration = generation == requestedGeneration && isCurrentBackgroundTarget(backgroundTargetID)
        var skipPending = false
        if sameGeneration && !needsDraw {
            statistics.identicalPresentedSkips += 1
        } else if sameGeneration, let frame = latestFrame {
            let key = SubmissionKey(generation: generation, frameID: frame.id, viewID: viewID,
                                    viewport: viewport, canvas: requestedSize)
            skipPending = shouldSkipPending(key, retryAfter: retryAfter)
        }
        lock.unlock()
        guard sameGeneration, needsDraw, !skipPending else { return }
        guard let (descriptor, drawable) = acquire() else {
            #if os(iOS)
            if Self.drawsOnArrival {
                lock.withLock {
                    guard self.generation == requestedGeneration, isCurrentBackgroundTarget(backgroundTargetID),
                          let view = arrivalView, ObjectIdentifier(view) == viewID, let frame = latestFrame else { return }
                    let key = SubmissionKey(generation: self.generation, frameID: frame.id, viewID: viewID,
                                            viewport: self.viewport, canvas: requestedSize)
                    guard arrivalRetry?.key != key || (arrivalRetry?.attempts ?? 0) < 2 else { return }
                    // No drawable means no pending Metal submission, but the
                    // newest frame still needs a chance to present if video goes idle.
                    arrivalAcquisitionFailure = (key, CACurrentMediaTime())
                    scheduleArrivalRetry(after: retryAfter, period: retryAfter)
                }
            }
            #endif
            return
        }

        let acquisitionDuration = max(0, CACurrentMediaTime() - drawStart)
        // Drawable acquisition can wait. Select and check the actual frame and canvas once we have a target.
        let canvas = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        lock.lock()
        guard isCurrentBackgroundTarget(backgroundTargetID) else {
            lock.unlock()
            return
        }
        let frame = latestFrame
        let generation = self.generation
        let viewport = self.viewport
        let selectionTime = CACurrentMediaTime()
        #if os(iOS)
        let selectedArrivalRevision = arrivalRevision
        #endif
        if generation == requestedGeneration {
            statistics.drawableAcquisitions += 1
            statistics.totalDrawableAcquisitionSeconds += acquisitionDuration
            statistics.maximumDrawableAcquisitionSeconds = max(statistics.maximumDrawableAcquisitionSeconds, acquisitionDuration)
        }
        let key = frame.map {
            SubmissionKey(generation: generation, frameID: $0.id, viewID: viewID,
                          viewport: viewport, canvas: canvas)
        }
        let skipSelected = generation == requestedGeneration &&
            key.map { shouldSkipPending($0, retryAfter: retryAfter) } == true
        lock.unlock()
        guard generation == requestedGeneration, !skipSelected,
              let command = commandQueue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else { return }

        var submittedKey: SubmissionKey?
        if let frame {
            let remote = frame.size
            if let key, let image = viewport.imageRect(viewSize: canvas, remoteSize: remote) {
                submittedKey = key
                let rect = SIMD4<Float>(
                    Float(image.minX / canvas.width), Float(image.minY / canvas.height),
                    Float(image.width / canvas.width), Float(image.height / canvas.height)
                )
                let isExact1to1 = abs(image.width - remote.width) < 0.75 && abs(image.height - remote.height) < 0.75
                encode(frame.content, rect: rect, exact1to1: isExact1to1, into: encoder)
            }
        }
        encoder.endEncoding()
        if let refreshTarget, refreshTarget.guardedDeadline,
           submittedKey == nil || CACurrentMediaTime() >= refreshTarget.render { return }
        lock.lock()
        let isCurrent = generation == self.generation && isCurrentBackgroundTarget(backgroundTargetID)
        if isCurrent, let submittedKey {
            if pendingSubmission?.key == submittedKey { statistics.duplicatePendingSubmissions += 1 }
            pendingSubmission = (submittedKey, CACurrentMediaTime())
            #if os(iOS)
            arrivalAcquisitionFailure = nil
            if Self.drawsOnArrival, arrivalRetry?.key != submittedKey || (arrivalRetry?.attempts ?? 0) < 2 {
                scheduleArrivalRetry(after: retryAfter, period: retryAfter)
            }
            #endif
        }
        #if DEBUG
        if isCurrent, Self.collectsDiagnostics {
            gpuCommandsInFlight += 1
            statistics.peakGPUCommandsInFlight = max(statistics.peakGPUCommandsInFlight, gpuCommandsInFlight)
            if refreshTarget?.filledAfterCallback == true { statistics.metalDeadlineFillSubmissions += 1 }
        }
        #endif
        lock.unlock()
        guard isCurrent else { return }
        let requestTime = CACurrentMediaTime()
        #if DEBUG
        let gpuTiming: GPUTimingCell? = Self.collectsDiagnostics && submittedKey != nil ? GPUTimingCell(request: requestTime) { [weak self] gpuStart, gpuEnd, presented, presentCall in
            guard let self else { return }
            self.lock.withLock {
                guard self.generation == generation, self.isCurrentBackgroundTarget(backgroundTargetID) else { return }
                self.statistics.metalGPUTimingSamples += 1
                self.statistics.totalPresentRequestToGPUStartSeconds += gpuStart - requestTime
                self.statistics.totalGPUExecutionSeconds += gpuEnd - gpuStart
                self.statistics.totalGPUEndToDisplaySeconds += presented - gpuEnd
                if let refreshTarget, let presentCall {
                    self.statistics.refreshTargets.record(refreshTarget, presentCall: presentCall, gpuEnd: gpuEnd, presented: presented)
                }
            }
        } : nil
        #endif
        command.addCompletedHandler { [weak self, frame, availableGPU] command in
            #if DEBUG
            gpuTiming?.complete(start: command.gpuStartTime, end: command.gpuEndTime)
            #endif
            // Keep the pixel buffer and its Core Video texture alive while Metal samples it.
            withExtendedLifetime(frame) {}
            #if DEBUG
            if Self.collectsDiagnostics, let self {
                self.lock.withLock { self.gpuCommandsInFlight -= 1 }
            }
            #endif
            availableGPU.signal()
            if command.status == .error {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let failure: (@MainActor () -> Void)? = self.lock.withLock {
                        guard generation == self.generation,
                              self.isCurrentBackgroundTarget(backgroundTargetID) else { return nil }
                        return self.onRenderFailure
                    }
                    failure?()
                }
            }
            #if os(iOS)
            if let self, Self.drawsOnArrival {
                self.lock.withLock {
                    if self.arrivalRevision != selectedArrivalRevision {
                        if Self.drawsInBackground || Self.usesDirectMainArrival { self.backgroundGPUReleased = true }
                        self.scheduleArrivalDraw()
                    }
                }
            }
            #endif
        }
        if let submittedKey, let frame {
            #if DEBUG && os(iOS)
            let observationPixels = lock.withLock { onScrollPresentation == nil ? nil : frame.pixels }
            #else
            let observationPixels: CVPixelBuffer? = nil
            #endif
            #if DEBUG
            let timingObserver: ((Double) -> Void)? = gpuTiming.map { cell in { cell.presented($0) } }
            #else
            let timingObserver: ((Double) -> Void)? = nil
            #endif
            observePresentation(of: drawable, key: submittedKey, remote: frame.size, readyTime: frame.readyTime,
                                selectionTime: selectionTime, requestTime: requestTime,
                                backgroundTargetID: backgroundTargetID, pixels: observationPixels, onPresented: timingObserver)
        }
        if refreshTarget == nil { command.present(drawable) }
        committed = true
        command.commit()
        #if os(iOS)
        didCommit?(selectedArrivalRevision)
        #endif
        // A drawable delivered by CAMetalDisplayLink presents itself after commands are committed.
        if refreshTarget != nil {
            #if DEBUG
            gpuTiming?.callingPresent(at: CACurrentMediaTime())
            #endif
            drawable.present()
        }
    }
}
