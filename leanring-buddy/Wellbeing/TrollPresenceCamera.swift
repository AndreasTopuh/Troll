//
//  TrollPresenceCamera.swift
//  leanring-buddy
//
//  Troll's eyes for "Notice tiredness": the webcam at 640×480, about 8 frames
//  a second through Apple Vision's face landmarks — on this Mac only. Each
//  frame becomes a TrollFaceReading (numbers: face there, eye openness, gaze,
//  head angle); every 3rd frame also a TrollBodyReading (body pose joints,
//  and the built-in classifier's "phone" confidence when a phone is likely).
//  The picture itself is dropped right away, never saved or sent.
//
//  Replaces TrackerMode's Python webcam path (OpenCV + MediaPipe
//  FaceLandmarker) with AVFoundation + Vision, so no Python is needed.
//

import AVFoundation
import CoreGraphics
import Vision

nonisolated final class TrollPresenceCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    /// ~8 analysed frames a second: enough to see a blink (100–400 ms) and a
    /// 3-second eye closure, at a few percent of one core.
    static let secondsBetweenAnalyzedFrames: TimeInterval = 0.125
    /// Short: it is shown on one panel line (System Settings → Privacy &
    /// Security → Camera is where the user turns it on).
    static let accessDeniedText = "No camera access (Privacy settings)"

    /// Called on the camera queue for every analysed frame. Set before start().
    var onFaceReading: (@Sendable (TrollFaceReading) -> Void)?
    /// Called on the camera queue with each body pose (about 3 a second). Set before start().
    var onBodyReading: (@Sendable (TrollBodyReading) -> Void)?
    /// Body pose on every 3rd analysed frame: ~2.7 a second, ~6 ms each
    /// (measured on M3 Pro, 640×480). The phone classifier (~6 ms) runs at
    /// most once a second, only when a phone is likely (TrollPhoneEvidence).
    static let analyzedFramesPerBodyPose = 3

    private let captureSession = AVCaptureSession()
    private let frameQueue = DispatchQueue(label: "org.example.Troll.presence-camera")
    private var isSessionConfigured = false
    /// 1280×720 while the Troll Care window shows the picture large; 640×480
    /// otherwise (cheaper, and enough for the numbers).
    private var wantsLargePreview = false
    private var lastAnalyzedFrameUptime: TimeInterval = 0
    private var visionErrorCount = 0
    /// Faces first: revision 3 gives smooth yaw AND pitch. The landmarks
    /// request alone gives no pitch and yaw in 45° steps (measured on
    /// steve.jpg: pitch nil, yaw -0.785 vs -0.806 / pitch 0.445 here).
    private let faceRectanglesRequest: VNDetectFaceRectanglesRequest = {
        let faceRectanglesRequest = VNDetectFaceRectanglesRequest()
        faceRectanglesRequest.revision = VNDetectFaceRectanglesRequestRevision3
        return faceRectanglesRequest
    }()
    private let faceLandmarksRequest: VNDetectFaceLandmarksRequest = {
        let faceLandmarksRequest = VNDetectFaceLandmarksRequest()
        faceLandmarksRequest.revision = VNDetectFaceLandmarksRequestRevision3
        return faceLandmarksRequest
    }()
    private let bodyPoseRequest = VNDetectHumanBodyPoseRequest()
    /// Apple's built-in classifier (1,303 labels, one of them "phone").
    private let imageClassificationRequest = VNClassifyImageRequest()
    private var analyzedFramesSinceBodyPose = 0
    private var lastPhoneClassificationUptime: TimeInterval = 0

    /// Starts the camera. Returns nil when it runs, otherwise a short reason
    /// for the panel. Asks for camera access the first time.
    func start() async -> String? {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else { return Self.accessDeniedText }
        default:
            return Self.accessDeniedText
        }
        return await withCheckedContinuation { startContinuation in
            frameQueue.async {
                if !self.isSessionConfigured {
                    if let configurationProblem = self.configureSession() {
                        startContinuation.resume(returning: configurationProblem)
                        return
                    }
                    self.isSessionConfigured = true
                }
                if !self.captureSession.isRunning {
                    self.captureSession.startRunning()
                }
                startContinuation.resume(returning: self.captureSession.isRunning ? nil : "Camera busy — another app has it")
            }
        }
    }

    /// For the live preview in the Troll Care window only.
    var previewCaptureSession: AVCaptureSession { captureSession }

    func stop() {
        frameQueue.async {
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
        }
    }

    /// Sharper picture while the Troll Care window is open.
    func setLargePreview(_ wantsLargePreview: Bool) {
        frameQueue.async {
            self.wantsLargePreview = wantsLargePreview
            guard self.isSessionConfigured else { return }
            self.captureSession.beginConfiguration()
            self.applyPreferredSessionPreset()
            self.captureSession.commitConfiguration()
        }
    }

    /// Call between beginConfiguration() and commitConfiguration().
    private func applyPreferredSessionPreset() {
        let preferredPresets: [AVCaptureSession.Preset] = wantsLargePreview
            ? [.hd1280x720, .vga640x480, .low]
            : [.vga640x480, .low]
        guard let usablePreset = preferredPresets.first(where: { captureSession.canSetSessionPreset($0) }),
              captureSession.sessionPreset != usablePreset else { return }
        captureSession.sessionPreset = usablePreset
        print("📷 Presence camera: \(usablePreset.rawValue)")
    }

    /// Built-in camera first, then a USB webcam (an iPhone Continuity Camera
    /// is skipped: it is usually not pointed at the user).
    private func configureSession() -> String? {
        let cameraDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        guard let cameraDevice = cameraDiscovery.devices.first(where: { $0.deviceType == .builtInWideAngleCamera })
            ?? cameraDiscovery.devices.first
            ?? AVCaptureDevice.default(for: .video) else {
            return "No camera found."
        }
        let cameraInput: AVCaptureDeviceInput
        do {
            cameraInput = try AVCaptureDeviceInput(device: cameraDevice)
        } catch {
            print("📷 Presence camera: could not open \(cameraDevice.localizedName) (\(error.localizedDescription))")
            return "Could not open the camera"
        }

        captureSession.beginConfiguration()
        defer { captureSession.commitConfiguration() }
        guard captureSession.canAddInput(cameraInput) else { return "Could not use the camera." }
        captureSession.addInput(cameraInput)
        applyPreferredSessionPreset()

        let videoOutput = AVCaptureVideoDataOutput()
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        videoOutput.setSampleBufferDelegate(self, queue: frameQueue)
        guard captureSession.canAddOutput(videoOutput) else { return "Could not read frames from the camera." }
        captureSession.addOutput(videoOutput)
        print("📷 Presence camera: \(cameraDevice.localizedName), \(captureSession.sessionPreset.rawValue)")
        return nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let currentUptime = ProcessInfo.processInfo.systemUptime
        guard currentUptime - lastAnalyzedFrameUptime >= Self.secondsBetweenAnalyzedFrames,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastAnalyzedFrameUptime = currentUptime

        let imageSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        let frameDate = Date()
        let frameBrightness = Self.meanBrightness(of: pixelBuffer)
        let frameRequestHandler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        var faceReading: TrollFaceReading
        do {
            try frameRequestHandler.perform([faceRectanglesRequest])
            let detectedFaces = faceRectanglesRequest.results ?? []
            if detectedFaces.isEmpty {
                faceReading = .noFace(at: frameDate)
            } else {
                // Landmarks for the faces just found (keeps their yaw/pitch).
                faceLandmarksRequest.inputFaceObservations = detectedFaces
                try frameRequestHandler.perform([faceLandmarksRequest])
                faceReading = Self.faceReading(from: faceLandmarksRequest.results ?? [], imageSize: imageSize, date: frameDate)
            }
        } catch {
            visionErrorCount += 1
            if visionErrorCount <= 3 { print("⚠️ Presence camera: Vision failed (\(error.localizedDescription))") }
            faceReading = .noFace(at: frameDate)
        }
        // Light and picture shape are known even when no face is found.
        faceReading.frameBrightness = frameBrightness
        faceReading.imageAspectRatio = imageSize.height > 0 ? Double(imageSize.width / imageSize.height) : nil
        onFaceReading?(faceReading)
        analyzeBody(with: frameRequestHandler, faceReading: faceReading, frameDate: frameDate, currentUptime: currentUptime)
    }

    /// Every 3rd analysed frame: the body pose, and — when the head is bowed
    /// or both hands are together in front of the chest — the classifier's
    /// "phone" confidence. Only joints and numbers leave this function.
    private func analyzeBody(with frameRequestHandler: VNImageRequestHandler, faceReading: TrollFaceReading, frameDate: Date, currentUptime: TimeInterval) {
        analyzedFramesSinceBodyPose += 1
        guard let onBodyReading, analyzedFramesSinceBodyPose >= Self.analyzedFramesPerBodyPose else { return }
        analyzedFramesSinceBodyPose = 0
        var bodyReading = TrollBodyReading.noBody(at: frameDate)
        do {
            try frameRequestHandler.perform([bodyPoseRequest])
            if let nearestBody = Self.nearestBody(in: bodyPoseRequest.results ?? []) {
                bodyReading = Self.bodyReading(from: nearestBody, date: frameDate)
            }
            if TrollPhoneEvidence.shouldClassify(
                headPitchInRadians: faceReading.headPitchInRadians,
                areHandsTogether: TrollBodyGeometry.areHandsTogetherInFrontOfChest(bodyReading),
                secondsSinceLastClassification: currentUptime - lastPhoneClassificationUptime
            ) {
                lastPhoneClassificationUptime = currentUptime
                try frameRequestHandler.perform([imageClassificationRequest])
                let phoneClassification = (imageClassificationRequest.results ?? []).first { $0.identifier == "phone" }
                bodyReading.phoneConfidence = Double(phoneClassification?.confidence ?? 0)
            }
        } catch {
            visionErrorCount += 1
            if visionErrorCount <= 3 { print("⚠️ Presence camera: body pose failed (\(error.localizedDescription))") }
        }
        bodyReading.imageAspectRatio = faceReading.imageAspectRatio
        onBodyReading(bodyReading)
    }

    /// The person nearest the camera: the widest shoulders.
    static func nearestBody(in bodyObservations: [VNHumanBodyPoseObservation]) -> VNHumanBodyPoseObservation? {
        bodyObservations.max { firstObservation, secondObservation in
            (TrollBodyGeometry.shoulderWidth(bodyReading(from: firstObservation, date: Date())) ?? 0)
                < (TrollBodyGeometry.shoulderWidth(bodyReading(from: secondObservation, date: Date())) ?? 0)
        }
    }

    /// The joints Troll uses, 0…1 from the top-left (Vision counts from the
    /// bottom-left); joints Vision is unsure of are left out.
    static func bodyReading(from bodyObservation: VNHumanBodyPoseObservation, date: Date) -> TrollBodyReading {
        let recognizedPoints = (try? bodyObservation.recognizedPoints(.all)) ?? [:]
        func point(_ jointName: VNHumanBodyPoseObservation.JointName) -> CGPoint? {
            guard let recognizedPoint = recognizedPoints[jointName],
                  recognizedPoint.confidence >= TrollBodyGeometry.minimumJointConfidence else { return nil }
            return CGPoint(x: recognizedPoint.location.x, y: 1 - recognizedPoint.location.y)
        }
        return TrollBodyReading(
            date: date,
            nose: point(.nose), neck: point(.neck),
            leftShoulder: point(.leftShoulder), rightShoulder: point(.rightShoulder),
            leftElbow: point(.leftElbow), rightElbow: point(.rightElbow),
            leftWrist: point(.leftWrist), rightWrist: point(.rightWrist),
            leftHip: point(.leftHip), rightHip: point(.rightHip)
        )
    }

    /// Mean of the luma plane (every 16th pixel), 0 black … 1 white. The
    /// output format is bi-planar YCbCr, so plane 0 is brightness.
    static func meanBrightness(of pixelBuffer: CVPixelBuffer) -> Double? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 1,
              let lumaBaseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
        let lumaWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let lumaHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let lumaBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let lumaBytes = lumaBaseAddress.assumingMemoryBound(to: UInt8.self)
        var brightnessSum = 0
        var sampleCount = 0
        for rowIndex in stride(from: 0, to: lumaHeight, by: 16) {
            for columnIndex in stride(from: 0, to: lumaWidth, by: 16) {
                brightnessSum += Int(lumaBytes[rowIndex * lumaBytesPerRow + columnIndex])
                sampleCount += 1
            }
        }
        return sampleCount > 0 ? Double(brightnessSum) / Double(sampleCount) / 255 : nil
    }

    /// The largest face in the frame, turned into numbers.
    static func faceReading(from faceObservations: [VNFaceObservation], imageSize: CGSize, date: Date) -> TrollFaceReading {
        guard let largestFace = faceObservations.max(by: {
            $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height
        }) else {
            return .noFace(at: date)
        }
        let faceLandmarks = largestFace.landmarks
        let leftEyeOutline = faceLandmarks?.leftEye?.pointsInImage(imageSize: imageSize) ?? []
        let rightEyeOutline = faceLandmarks?.rightEye?.pointsInImage(imageSize: imageSize) ?? []

        let eyeOpennessValues = [leftEyeOutline, rightEyeOutline].compactMap { TrollFaceGeometry.eyeOpenness(eyeOutlinePoints: $0) }
        let averageEyeOpenness = eyeOpennessValues.isEmpty ? nil : eyeOpennessValues.reduce(0, +) / Double(eyeOpennessValues.count)

        var gazeRatios: [Double] = []
        if let leftPupil = faceLandmarks?.leftPupil?.pointsInImage(imageSize: imageSize).first,
           let leftGazeRatio = TrollFaceGeometry.gazeRatio(eyeOutlinePoints: leftEyeOutline, pupil: leftPupil) {
            gazeRatios.append(leftGazeRatio)
        }
        if let rightPupil = faceLandmarks?.rightPupil?.pointsInImage(imageSize: imageSize).first,
           let rightGazeRatio = TrollFaceGeometry.gazeRatio(eyeOutlinePoints: rightEyeOutline, pupil: rightPupil) {
            gazeRatios.append(rightGazeRatio)
        }
        let averageGazeRatio = gazeRatios.isEmpty ? nil : gazeRatios.reduce(0, +) / Double(gazeRatios.count)

        // Mouth openness = inner-lip height ÷ mouth (outer-lip) width, for yawns.
        var mouthOpenness: Double?
        if let innerLipPoints = faceLandmarks?.innerLips?.pointsInImage(imageSize: imageSize),
           let outerLipPoints = faceLandmarks?.outerLips?.pointsInImage(imageSize: imageSize),
           let innerLipTop = innerLipPoints.map(\.y).max(), let innerLipBottom = innerLipPoints.map(\.y).min(),
           let mouthLeft = outerLipPoints.map(\.x).min(), let mouthRight = outerLipPoints.map(\.x).max(),
           mouthRight > mouthLeft {
            mouthOpenness = Double((innerLipTop - innerLipBottom) / (mouthRight - mouthLeft))
        }

        // The outlines the HUD draws over the picture: points 0…1 from the
        // left/top of the image (Vision counts from the bottom-left).
        func outline(_ kind: String, _ landmarkRegion: VNFaceLandmarkRegion2D?, isClosed: Bool) -> TrollFaceOutline? {
            guard let landmarkRegion, imageSize.width > 0, imageSize.height > 0 else { return nil }
            let outlinePoints = landmarkRegion.pointsInImage(imageSize: imageSize).map {
                CGPoint(x: $0.x / imageSize.width, y: 1 - $0.y / imageSize.height)
            }
            return outlinePoints.isEmpty ? nil : TrollFaceOutline(kind: kind, points: outlinePoints, isClosed: isClosed)
        }
        let landmarkOutlines = [
            outline("faceContour", faceLandmarks?.faceContour, isClosed: false),
            outline("leftEyebrow", faceLandmarks?.leftEyebrow, isClosed: false),
            outline("rightEyebrow", faceLandmarks?.rightEyebrow, isClosed: false),
            outline("leftEye", faceLandmarks?.leftEye, isClosed: true),
            outline("rightEye", faceLandmarks?.rightEye, isClosed: true),
            outline("nose", faceLandmarks?.nose, isClosed: false),
            outline("noseCrest", faceLandmarks?.noseCrest, isClosed: false),
            outline("medianLine", faceLandmarks?.medianLine, isClosed: false),
            outline("outerLips", faceLandmarks?.outerLips, isClosed: true),
            outline("innerLips", faceLandmarks?.innerLips, isClosed: true)
        ].compactMap { $0 }
        let pupilPoints = [outline("leftPupil", faceLandmarks?.leftPupil, isClosed: false), outline("rightPupil", faceLandmarks?.rightPupil, isClosed: false)]
            .compactMap { $0?.points.first }

        // Vision's boundingBox is normalised with the origin at the bottom-left.
        let faceBox = largestFace.boundingBox
        let faceCenterFromTopLeft = CGPoint(x: faceBox.midX, y: 1 - faceBox.midY)
        var faceReading = TrollFaceReading(
            date: date,
            isFaceVisible: true,
            eyeOpenness: averageEyeOpenness,
            gazeRatio: averageGazeRatio,
            headYawInRadians: largestFace.yaw?.doubleValue,
            headPitchInRadians: largestFace.pitch?.doubleValue,
            faceCenterFromTopLeft: faceCenterFromTopLeft,
            mouthOpenness: mouthOpenness
        )
        faceReading.headRollInRadians = largestFace.roll?.doubleValue
        faceReading.browEyeGap = TrollBrowMeasure.browEyeGap(
            leftEyebrowPoints: faceLandmarks?.leftEyebrow?.pointsInImage(imageSize: imageSize) ?? [],
            leftEyePoints: leftEyeOutline,
            rightEyebrowPoints: faceLandmarks?.rightEyebrow?.pointsInImage(imageSize: imageSize) ?? [],
            rightEyePoints: rightEyeOutline
        )
        faceReading.faceBoxFromTopLeft = CGRect(x: faceBox.minX, y: 1 - faceBox.maxY, width: faceBox.width, height: faceBox.height)
        faceReading.landmarkOutlines = landmarkOutlines
        faceReading.pupilPoints = pupilPoints
        return faceReading
    }
}
