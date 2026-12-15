import AVFoundation
import Photos
import ReplayKit

class SampleHandler: RPBroadcastSampleHandler {
  private var assetWriter: AVAssetWriter?
  private var videoInput: AVAssetWriterInput?
  private var audioAppInput: AVAssetWriterInput?
  private var audioMicInput: AVAssetWriterInput?
  private var sessionStarted = false
  private var outputURL: URL?
  private let writeQueue = DispatchQueue(label: "com.sonsino.broadcast.write")

  override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("teleprompter-screen-\(Int(Date().timeIntervalSince1970)).mp4")
    try? FileManager.default.removeItem(at: url)
    outputURL = url
    assetWriter = nil
    videoInput = nil
    audioAppInput = nil
    audioMicInput = nil
    sessionStarted = false
    let center = CFNotificationCenterGetDarwinNotifyCenter()
    CFNotificationCenterPostNotification(
      center,
      CFNotificationName("com.sonsino.teleprompterFlutter.broadcastStarted" as CFString),
      nil,
      nil,
      true
    )
  }

  private func setupWriterIfNeeded(firstVideoBuffer: CMSampleBuffer) {
    guard assetWriter == nil, let url = outputURL else { return }
    var w = 1080
    var h = 1920
    if let pb = CMSampleBufferGetImageBuffer(firstVideoBuffer) {
      w = max(2, CVPixelBufferGetWidth(pb) & ~1)
      h = max(2, CVPixelBufferGetHeight(pb) & ~1)
    }

    do {
      let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
      let vSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: w,
        AVVideoHeightKey: h,
        AVVideoCompressionPropertiesKey: [
          AVVideoAverageBitRateKey: 4_000_000,
          AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        ],
      ]
      let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
      vIn.expectsMediaDataInRealTime = true
      if writer.canAdd(vIn) { writer.add(vIn) }

      let aSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVNumberOfChannelsKey: 2,
        AVSampleRateKey: 44100,
        AVEncoderBitRateKey: 128000,
      ]
      let aApp = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
      aApp.expectsMediaDataInRealTime = true
      if writer.canAdd(aApp) { writer.add(aApp) }

      let aMic = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
      aMic.expectsMediaDataInRealTime = true
      if writer.canAdd(aMic) { writer.add(aMic) }

      writer.startWriting()
      let pts = CMSampleBufferGetPresentationTimeStamp(firstVideoBuffer)
      writer.startSession(atSourceTime: pts)

      self.assetWriter = writer
      self.videoInput = vIn
      self.audioAppInput = aApp
      self.audioMicInput = aMic
      self.sessionStarted = true
    } catch {
      finishBroadcastWithError(error)
    }
  }

  override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
    guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
    writeQueue.async { [weak self] in
      guard let self = self else { return }

      switch sampleBufferType {
      case .video:
        if self.assetWriter == nil {
          self.setupWriterIfNeeded(firstVideoBuffer: sampleBuffer)
        }
        guard let writer = self.assetWriter, writer.status == .writing else { return }
        if let vIn = self.videoInput, vIn.isReadyForMoreMediaData {
          vIn.append(sampleBuffer)
        }
      case .audioApp:
        guard let writer = self.assetWriter, writer.status == .writing, self.sessionStarted else { return }
        if let aApp = self.audioAppInput, aApp.isReadyForMoreMediaData {
          aApp.append(sampleBuffer)
        }
      case .audioMic:
        guard let writer = self.assetWriter, writer.status == .writing, self.sessionStarted else { return }
        if let aMic = self.audioMicInput, aMic.isReadyForMoreMediaData {
          aMic.append(sampleBuffer)
        }
      @unknown default:
        break
      }
    }
  }

  override func broadcastFinished() {
    let sem = DispatchSemaphore(value: 0)
    writeQueue.async { [weak self] in
      guard let self = self, let writer = self.assetWriter, let url = self.outputURL else {
        sem.signal()
        return
      }
      self.videoInput?.markAsFinished()
      self.audioAppInput?.markAsFinished()
      self.audioMicInput?.markAsFinished()
      writer.finishWriting {
        guard writer.status == .completed else {
          self.assetWriter = nil
          sem.signal()
          return
        }
        let group = DispatchGroup()

        group.enter()
        if let uploadURL = URL(string: "http://192.168.1.202:3456/api/multicam-upload?room=LIVE&device=iphone") {
          var req = URLRequest(url: uploadURL)
          req.httpMethod = "POST"
          req.timeoutInterval = 12
          let task = URLSession.shared.uploadTask(with: req, fromFile: url) { _, _, _ in
            group.leave()
          }
          task.resume()
        } else {
          group.leave()
        }

        group.enter()
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
          guard status == .authorized || status == .limited else {
            group.leave()
            return
          }
          PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
          }) { _, _ in
            group.leave()
          }
        }

        group.notify(queue: self.writeQueue) {
          try? FileManager.default.removeItem(at: url)
          self.assetWriter = nil
          sem.signal()
        }
      }
    }
    _ = sem.wait(timeout: .now() + 14.0)
  }
}
