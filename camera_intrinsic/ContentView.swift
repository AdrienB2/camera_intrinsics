import SwiftUI
import UIKit
@preconcurrency import AVFoundation
import Combine
import CoreMedia
import simd

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {
        uiView.previewLayer.session = session
    }
}

final class PreviewContainerView: UIView {
    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }

    var previewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }
}

nonisolated struct IntrinsicsFrame: Codable {
    let name: String
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float
}

nonisolated struct CaptureManifest: Codable {
    let w: Int
    let h: Int
    let frames: [IntrinsicsFrame]
}

final class CameraIntrinsicsViewModel: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureFileOutputRecordingDelegate {
    @Published var fx: Float = 0
    @Published var fy: Float = 0
    @Published var cx: Float = 0
    @Published var cy: Float = 0
    @Published var selectedFPS: Int = 30
    @Published var isRecording = false
    @Published var recordedFrameCount = 0
    @Published var statusMessage = "Preparing camera..."
    @Published var availableFrameRates = [24, 30, 60]

    let captureSession = AVCaptureSession()

    private let captureQueue = DispatchQueue(label: "camera_intrinsics.capture_queue")
    private let videoOutput = AVCaptureVideoDataOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let preferredFrameRates = [24, 30, 60, 120, 240]
    private let targetDimensions = CMVideoDimensions(width: 1280, height: 720)
    private var videoDevice: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    nonisolated(unsafe) private var recordedFrames: [IntrinsicsFrame] = []
    nonisolated(unsafe) private var activeCaptureFolderURL: URL?
    nonisolated(unsafe) private var activeVideoURL: URL?
    nonisolated(unsafe) private var activeFPS = 30
    nonisolated(unsafe) private var frameIndex = 0
    nonisolated(unsafe) private var shouldRecordIntrinsics = false

    override init() {
        super.init()
        requestCameraAccess()
    }

    func updateFPS(_ fps: Int) {
        selectedFPS = fps
        captureQueue.async { [weak self] in
            self?.applyFrameRate(fps)
        }
    }

    func toggleRecording() {
        captureQueue.async { [weak self] in
            guard let self else { return }

            if self.movieOutput.isRecording {
                self.shouldRecordIntrinsics = false
                self.movieOutput.stopRecording()
            } else {
                self.startRecording()
            }
        }
    }

    private func requestCameraAccess() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                if granted {
                    self?.configureSession()
                } else {
                    DispatchQueue.main.async {
                        self?.statusMessage = "Camera permission was denied."
                    }
                }
            }
        default:
            statusMessage = "Camera permission is required in Settings."
        }
    }

    private func configureSession() {
        captureQueue.async { [weak self] in
            guard let self else { return }

            self.captureSession.beginConfiguration()
            self.captureSession.sessionPreset = .hd1280x720

            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
                self.finishConfigurationWithError("Back camera is unavailable.")
                return
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard self.captureSession.canAddInput(input) else {
                    self.finishConfigurationWithError("Cannot add the camera input.")
                    return
                }

                self.captureSession.addInput(input)
                self.videoDevice = device
                self.videoInput = input
                self.publishAvailableFrameRates(for: device)
            } catch {
                self.finishConfigurationWithError("Cannot create the camera input: \(error.localizedDescription)")
                return
            }

            self.videoOutput.alwaysDiscardsLateVideoFrames = false
            self.videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            ]
            self.videoOutput.setSampleBufferDelegate(self, queue: self.captureQueue)

            if self.captureSession.canAddOutput(self.videoOutput) {
                self.captureSession.addOutput(self.videoOutput)
            }

            if self.captureSession.canAddOutput(self.movieOutput) {
                self.captureSession.addOutput(self.movieOutput)
            }

            self.applyFrameRate(self.activeFPS, reconfigureSession: false)
            self.configureConnections()
            self.captureSession.commitConfiguration()
            self.captureSession.startRunning()
        }
    }

    @discardableResult
    private func configureConnections() -> Bool {
        let connections = [
            videoOutput.connection(with: .video),
            movieOutput.connection(with: .video)
        ].compactMap { $0 }

        for connection in connections {
            if connection.isVideoRotationAngleSupported(90) {
                connection.videoRotationAngle = 90
            }

            if connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = .off
            }
        }

        if let videoConnection = videoOutput.connection(with: .video), videoConnection.isCameraIntrinsicMatrixDeliverySupported {
            videoConnection.isCameraIntrinsicMatrixDeliveryEnabled = true
            return true
        } else {
            DispatchQueue.main.async {
                self.statusMessage = "Camera intrinsics are not supported for this format."
            }
            return false
        }
    }

    private func applyFrameRate(_ fps: Int, reconfigureSession: Bool = true) {
        guard let device = videoDevice else { return }
        let format = formatForFrameRate(fps, device: device)
        let supportedFPS = format == nil ? closestSupportedFPS(to: fps, for: device) : fps
        let duration = CMTime(value: 1, timescale: CMTimeScale(supportedFPS))

        do {
            if reconfigureSession {
                captureSession.beginConfiguration()
            }
            try device.lockForConfiguration()
            if let format, device.activeFormat != format {
                device.activeFormat = format
            }
            if device.activeFormat.isAutoVideoFrameRateSupported {
                device.isAutoVideoFrameRateEnabled = false
            }
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
            let intrinsicsSupported = configureConnections()
            if reconfigureSession {
                captureSession.commitConfiguration()
            }

            activeFPS = supportedFPS
            DispatchQueue.main.async {
                self.selectedFPS = supportedFPS
                self.statusMessage = intrinsicsSupported
                    ? "Ready at \(supportedFPS) fps"
                    : "No intrinsics at \(supportedFPS) fps"
            }
        } catch {
            if reconfigureSession {
                captureSession.commitConfiguration()
            }
            DispatchQueue.main.async {
                self.statusMessage = "Could not set FPS: \(error.localizedDescription)"
            }
        }
    }

    private func closestSupportedFPS(to requestedFPS: Int, for device: AVCaptureDevice) -> Int {
        let rates = supportedPreferredFrameRates(for: device)
        if rates.contains(requestedFPS) {
            return requestedFPS
        }

        if let nearestRate = rates.min(by: { abs($0 - requestedFPS) < abs($1 - requestedFPS) }) {
            return nearestRate
        }

        let ranges = device.activeFormat.videoSupportedFrameRateRanges
        if ranges.contains(where: { Double(requestedFPS) >= $0.minFrameRate && Double(requestedFPS) <= $0.maxFrameRate }) {
            return requestedFPS
        }

        return preferredFrameRates.min { lhs, rhs in
            let lhsDistance = distanceFromSupportedRange(Double(lhs), ranges: ranges)
            let rhsDistance = distanceFromSupportedRange(Double(rhs), ranges: ranges)
            return lhsDistance < rhsDistance
        } ?? requestedFPS
    }

    private func publishAvailableFrameRates(for device: AVCaptureDevice) {
        let rates = supportedPreferredFrameRates(for: device)
        DispatchQueue.main.async {
            self.availableFrameRates = rates.isEmpty ? [24, 30] : rates
            if !self.availableFrameRates.contains(self.selectedFPS) {
                self.selectedFPS = self.availableFrameRates.first ?? 30
            }
        }
    }

    private func supportedPreferredFrameRates(for device: AVCaptureDevice) -> [Int] {
        preferredFrameRates.filter { fps in
            formatForFrameRate(fps, device: device) != nil
        }
    }

    private func formatForFrameRate(_ fps: Int, device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        let targetFPS = Double(fps)
        let matchingFormats = device.formats.filter { format in
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return dimensions.width == targetDimensions.width
                && dimensions.height == targetDimensions.height
                && format.videoSupportedFrameRateRanges.contains {
                    targetFPS >= $0.minFrameRate && targetFPS <= $0.maxFrameRate
                }
        }

        return matchingFormats.min { lhs, rhs in
            let lhsMaxFPS = lhs.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            let rhsMaxFPS = rhs.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            return lhsMaxFPS < rhsMaxFPS
        }
    }

    private func distanceFromSupportedRange(_ fps: Double, ranges: [AVFrameRateRange]) -> Double {
        ranges.map { range in
            if fps < range.minFrameRate {
                return range.minFrameRate - fps
            }
            if fps > range.maxFrameRate {
                return fps - range.maxFrameRate
            }
            return 0
        }.min() ?? 0
    }

    private func startRecording() {
        do {
            let folderURL = try createCaptureFolder()
            let videoURL = folderURL.appendingPathComponent("video.mov")

            recordedFrames.removeAll()
            frameIndex = 0
            recordedFrameCount = 0
            activeCaptureFolderURL = folderURL
            activeVideoURL = videoURL
            shouldRecordIntrinsics = true

            if FileManager.default.fileExists(atPath: videoURL.path) {
                try FileManager.default.removeItem(at: videoURL)
            }

            movieOutput.startRecording(to: videoURL, recordingDelegate: self)
            DispatchQueue.main.async {
                self.recordedFrameCount = 0
                self.isRecording = true
                self.statusMessage = "Recording..."
            }
        } catch {
            DispatchQueue.main.async {
                self.statusMessage = "Could not start recording: \(error.localizedDescription)"
            }
        }
    }

    private func createCaptureFolder() throws -> URL {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let rootURL = documentsURL.appendingPathComponent("IntrinsicsCaptures", isDirectory: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let captureURL = rootURL.appendingPathComponent("capture_\(formatter.string(from: Date()))", isDirectory: true)
        try FileManager.default.createDirectory(at: captureURL, withIntermediateDirectories: true)
        return captureURL
    }

    private func finishConfigurationWithError(_ message: String) {
        captureSession.commitConfiguration()
        DispatchQueue.main.async {
            self.statusMessage = message
        }
    }

    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let intrinsicData = CMGetAttachment(
            sampleBuffer,
            key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
            attachmentModeOut: nil
        ) as? Data else { return }

        let matrix = intrinsicData.withUnsafeBytes { buffer in
            buffer.load(as: simd_float3x3.self)
        }

        let currentFx = matrix.columns.0.x
        let currentFy = matrix.columns.1.y
        let currentCx = matrix.columns.2.x
        let currentCy = matrix.columns.2.y
        let currentFrameCount: Int

        if shouldRecordIntrinsics {
            let frame = IntrinsicsFrame(
                name: String(format: "frame_%04d", frameIndex + 1),
                fx: currentFx,
                fy: currentFy,
                cx: currentCx,
                cy: currentCy
            )
            recordedFrames.append(frame)
            frameIndex += 1
            currentFrameCount = recordedFrames.count
        } else {
            currentFrameCount = recordedFrames.count
        }

        DispatchQueue.main.async {
            self.fx = currentFx
            self.fy = currentFy
            self.cx = currentCx
            self.cy = currentCy
            self.recordedFrameCount = currentFrameCount
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        shouldRecordIntrinsics = false
        let frames = recordedFrames
        let jsonURL = activeCaptureFolderURL?.appendingPathComponent("intrinsics.json")

        DispatchQueue.main.async {
            self.isRecording = false
        }

        if let error {
            DispatchQueue.main.async {
                self.statusMessage = "Recording failed: \(error.localizedDescription)"
            }
            return
        }

        guard let jsonURL else {
            DispatchQueue.main.async {
                self.statusMessage = "Recording finished, but no capture folder was available."
            }
            return
        }

        do {
            let manifest = CaptureManifest(
                w: 720,
                h: 1280,
                frames: frames
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted]
            let data = try encoder.encode(manifest)
            try data.write(to: jsonURL, options: .atomic)

            DispatchQueue.main.async {
                self.statusMessage = "Saved \(frames.count) frames to \(jsonURL.deletingLastPathComponent().lastPathComponent)"
            }
        } catch {
            DispatchQueue.main.async {
                self.statusMessage = "JSON save failed: \(error.localizedDescription)"
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var viewModel = CameraIntrinsicsViewModel()

    var body: some View {
        VStack(spacing: 18) {
            CameraPreviewView(session: viewModel.captureSession)
                .aspectRatio(9 / 16, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(alignment: .topLeading) {
                    Text("720p")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.thinMaterial)
                        .clipShape(Capsule())
                        .padding(10)
                }

            Picker("FPS", selection: Binding(
                get: { viewModel.selectedFPS },
                set: { viewModel.updateFPS($0) }
            )) {
                ForEach(viewModel.availableFrameRates, id: \.self) { fps in
                    Text("\(fps) fps").tag(fps)
                }
            }
            .pickerStyle(.segmented)
            .disabled(viewModel.isRecording)

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("fx")
                    Spacer()
                    Text(viewModel.fx, format: .number.precision(.fractionLength(2)))
                }
                HStack {
                    Text("fy")
                    Spacer()
                    Text(viewModel.fy, format: .number.precision(.fractionLength(2)))
                }
                HStack {
                    Text("cx")
                    Spacer()
                    Text(viewModel.cx, format: .number.precision(.fractionLength(2)))
                }
                HStack {
                    Text("cy")
                    Spacer()
                    Text(viewModel.cy, format: .number.precision(.fractionLength(2)))
                }
                Divider()
                HStack {
                    Text("frames")
                    Spacer()
                    Text("\(viewModel.recordedFrameCount)")
                }
            }
            .font(.system(.body, design: .monospaced))
            .padding(14)
            .background(Color(uiColor: .secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            Button {
                viewModel.toggleRecording()
            } label: {
                Text(viewModel.isRecording ? "Stop Recording" : "Start Recording")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(viewModel.isRecording ? .red : .blue)

            Text(viewModel.statusMessage)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
    }
}
