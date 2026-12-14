import Foundation
import ScreenCaptureKit
import os

/// One screen recording: an `SCStream` that writes straight to a movie file through
/// `SCRecordingOutput`, so NotchBar never touches a frame itself and costs almost nothing
/// while recording. It reports what really happened (started, finished, failed, stopped by
/// the system) so the notch's red indicator can match it.
@available(macOS 15.0, *)
final class ScreenRecorder: NSObject, SCStreamDelegate, SCRecordingOutputDelegate, @unchecked Sendable {
    enum Event {
        /// The movie is complete on disk.
        case finished
        /// The recording output reported an error.
        case failed(String)
        /// The stream ended without us asking: the user stopped it from the menu bar, the
        /// display went away, or access was taken back. `nil` when there was no error to report.
        case stopped(String?)
    }

    private let handler: @Sendable (Event) -> Void
    private var stream: SCStream?
    private var output: SCRecordingOutput?
    private var stopRequested = false
    private let done = OSAllocatedUnfairLock(initialState: false)

    /// `handler` runs on an arbitrary queue.
    init(handler: @escaping @Sendable (Event) -> Void) {
        self.handler = handler
    }

    /// Starts recording to `url`. The recording output is added before the stream starts, so
    /// the first frame is kept. Throws if the stream can't start.
    func start(filter: SCContentFilter, configuration: SCStreamConfiguration, url: URL) async throws {
        let outputConfiguration = SCRecordingOutputConfiguration()
        outputConfiguration.outputURL = url
        outputConfiguration.videoCodecType = .h264
        outputConfiguration.outputFileType = .mov
        let output = SCRecordingOutput(configuration: outputConfiguration, delegate: self)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addRecordingOutput(output)
        self.stream = stream
        self.output = output
        try await stream.startCapture()
    }

    /// Asks the stream to stop. The movie is finished off in the background and `.finished`
    /// follows. Asking again does nothing.
    func stop() {
        guard !stopRequested, let stream else { return }
        stopRequested = true
        stream.stopCapture { [weak self] error in
            if let error { self?.finish(.stopped(error.localizedDescription)) }
            // A clean stop reports through the recording output. If that never arrives, the
            // indicator still has to go out, so end the session after a grace period.
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                guard let self, !self.done.withLock({ $0 }) else { return }
                self.finish(.stopped(nil))
            }
        }
    }

    /// Stops and waits for the movie to be finished, for quitting. The run loop keeps turning
    /// so callbacks that arrive on the main queue still get through.
    func stopAndWait(timeout: TimeInterval) {
        stop()
        let deadline = Date().addingTimeInterval(timeout)
        while !done.withLock({ $0 }), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }

    private func finish(_ event: Event) {
        done.withLock { $0 = true }
        handler(event)
    }

    // MARK: SCRecordingOutputDelegate

    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {}

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        finish(.finished)
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        finish(.failed(error.localizedDescription))
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        finish(.stopped(error.localizedDescription))
    }
}
