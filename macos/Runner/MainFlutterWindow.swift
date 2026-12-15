import AVFoundation
import Cocoa
import FlutterMacOS
import ScreenCaptureKit
import Vision

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    let registrar = flutterViewController.registrar(forPlugin: "NativeCameraPlugin")
    MacCameraManager.shared.register(messenger: registrar.messenger)
    let factory = MacCameraPlatformViewFactory()
    registrar.register(factory, withId: "com.sonsino/native_camera_view")

    super.awakeFromNib()
  }
}

final class MacCameraPlatformViewFactory: NSObject, FlutterPlatformViewFactory {
  func create(
    withViewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> NSView {
    return MacCameraPreviewNSView()
  }
}

final class MacCameraPreviewNSView: NSView {
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    self.wantsLayer = true
    self.layer?.backgroundColor = NSColor.black.cgColor
    MacCameraManager.shared.attachPreview(to: self)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func layout() {
    super.layout()
    MacCameraManager.shared.updatePreviewFrame(bounds)
  }
}

final class MacCameraManager: NSObject, AVCaptureFileOutputRecordingDelegate {
  static let shared = MacCameraManager()

  private var channel: FlutterMethodChannel?
  private let session = AVCaptureSession()
  private let sessionQueue = DispatchQueue(label: "com.sonsino.macos.camera.session")
  private let movieOutput = AVCaptureMovieFileOutput()
  private let cameraVideoOutput = AVCaptureVideoDataOutput()
  private let cameraAudioOutput = AVCaptureAudioDataOutput()
  private let audioQueue = DispatchQueue(label: "com.sonsino.macos.camera.audio")
  private var previewLayer: AVCaptureVideoPreviewLayer?
  private var screenDisplayLayer: AVSampleBufferDisplayLayer?
  private weak var previewContainer: NSView?
  private var pendingRecordResult: FlutterResult?
  private var pendingIsVertical = false
  private var isConfigured = false
  private var isCameraActive = false
  private var isScreenSharing = false

  // Latest camera frame for PiP recording compositing
  private let ciContext = CIContext()
  private let camFrameLock = NSLock()
  private var latestCameraBuffer: CVPixelBuffer?
  private var pipRect = CGRect(x: 0.71, y: 0.78, width: 0.26, height: 0.16)
  private var screenRect = CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0)
  private var isEqualSplit: Bool = false
  private var isAutoCenterEnabled: Bool = false
  private var faceCenterX: CGFloat = 0.5
  private var faceCenterY: CGFloat = 0.5
  private var lastVisionTime: CFTimeInterval = 0
  private let visionQueue = DispatchQueue(label: "com.sonsino.macos.vision.face")

  // ScreenCaptureKit state
  private let screenQueue = DispatchQueue(label: "com.sonsino.macos.screen.queue")
  private var activeStreamObj: Any?
  private var assetWriter: AVAssetWriter?
  private var videoWriterInput: AVAssetWriterInput?
  private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
  private var audioWriterInput: AVAssetWriterInput?
  private var isWritingScreen = false
  private var writerSessionStarted = false
  private var screenOutputURL: URL?
  private var screenCaptureWidth: Int = 1920
  private var screenCaptureHeight: Int = 1080

  private override init() {
    super.init()
  }

  func register(messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "com.sonsino/native_camera", binaryMessenger: messenger)
    ch.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    self.channel = ch
  }

  func attachPreview(to view: NSView) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.previewContainer = view
      if self.previewLayer == nil {
        let layer = AVCaptureVideoPreviewLayer(session: self.session)
        layer.videoGravity = .resizeAspect
        self.previewLayer = layer
      }
      if self.screenDisplayLayer == nil {
        let sLayer = AVSampleBufferDisplayLayer()
        sLayer.videoGravity = .resizeAspect
        self.screenDisplayLayer = sLayer
      }
      if let sLayer = self.screenDisplayLayer {
        sLayer.removeFromSuperlayer()
        view.layer?.addSublayer(sLayer)
      }
      if let layer = self.previewLayer {
        layer.removeFromSuperlayer()
        view.layer?.addSublayer(layer)
      }
      self.updateLayersLayout()
    }
  }

  func updatePreviewFrame(_ bounds: CGRect) {
    updateLayersLayout(explicitBounds: bounds)
  }

  private func updateLayersLayout(explicitBounds: CGRect? = nil) {
    guard let bounds = explicitBounds ?? previewContainer?.bounds else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)

    if isEqualSplit && isCameraActive && isScreenSharing && bounds.width > 100 && bounds.height > 100 {
      let gap: CGFloat = 10.0
      let isPortrait = bounds.height > bounds.width
      let sRect: CGRect
      let cRect: CGRect
      if isPortrait {
        let halfH = (bounds.height - 3.0 * gap) / 2.0
        let w = bounds.width - 2.0 * gap
        sRect = CGRect(x: gap, y: gap * 2.0 + halfH, width: w, height: halfH)
        cRect = CGRect(x: gap, y: gap, width: w, height: halfH)
      } else {
        let halfW = (bounds.width - 3.0 * gap) / 2.0
        let h = bounds.height - 2.0 * gap
        sRect = CGRect(x: gap, y: gap, width: halfW, height: h)
        cRect = CGRect(x: gap * 2.0 + halfW, y: gap, width: halfW, height: h)
      }
      if let sLayer = screenDisplayLayer {
        sLayer.isHidden = false
        sLayer.zPosition = 0
        sLayer.frame = sRect
        sLayer.cornerRadius = 12
        sLayer.masksToBounds = true
        sLayer.borderWidth = 1.5
        sLayer.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
        sLayer.videoGravity = .resizeAspect
      }
      if let camLayer = previewLayer {
        camLayer.isHidden = false
        camLayer.zPosition = 10
        camLayer.frame = cRect
        camLayer.cornerRadius = 12
        camLayer.masksToBounds = true
        camLayer.borderWidth = 1.5
        camLayer.borderColor = NSColor.white.withAlphaComponent(0.65).cgColor
        camLayer.videoGravity = .resizeAspectFill
      }
      CATransaction.commit()
      return
    }

    func cocoaRect(from norm: CGRect, in size: CGSize) -> CGRect {
      let w = size.width * norm.width
      let h = size.height * norm.height
      let x = size.width * norm.origin.x
      let y = size.height * (1.0 - norm.origin.y - norm.height)
      return CGRect(x: x, y: y, width: w, height: h)
    }

    if let sLayer = screenDisplayLayer {
      sLayer.isHidden = !isScreenSharing
      sLayer.zPosition = 0
      let isFull = screenRect.width >= 0.99 && screenRect.height >= 0.99
      if isFull || bounds.width <= 100 || bounds.height <= 100 {
        sLayer.frame = bounds
        sLayer.cornerRadius = 0
        sLayer.masksToBounds = false
        sLayer.borderWidth = 0
        sLayer.borderColor = nil
        sLayer.videoGravity = .resizeAspect
      } else {
        sLayer.frame = cocoaRect(from: screenRect, in: bounds.size)
        sLayer.cornerRadius = 12
        sLayer.masksToBounds = true
        sLayer.borderWidth = 1.5
        sLayer.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
        sLayer.videoGravity = .resizeAspectFill
      }
    }

    if let camLayer = previewLayer {
      camLayer.isHidden = !isCameraActive
      camLayer.zPosition = 10
      if isCameraActive && isScreenSharing && bounds.width > 100 && bounds.height > 100 {
        camLayer.frame = cocoaRect(from: pipRect, in: bounds.size)
        camLayer.cornerRadius = 14
        camLayer.masksToBounds = true
        camLayer.borderWidth = 2
        camLayer.borderColor = NSColor.white.withAlphaComponent(0.75).cgColor
        camLayer.videoGravity = .resizeAspectFill
      } else {
        camLayer.frame = bounds
        camLayer.cornerRadius = 0
        camLayer.masksToBounds = true
        camLayer.borderWidth = 0
        camLayer.borderColor = nil
      }
      applyAutoCenterTransform(to: camLayer)
    }

    CATransaction.commit()
  }

  private func applyAutoCenterTransform(to camLayer: CALayer) {
    if !isAutoCenterEnabled {
      camLayer.setAffineTransform(.identity)
      return
    }
    let zoom: CGFloat = 1.28
    let mirrored = (camLayer as? AVCaptureVideoPreviewLayer)?.connection?.isVideoMirrored ?? true
    let dxNorm = mirrored ? (faceCenterX - 0.5) : (0.5 - faceCenterX)
    let dyNorm = 0.5 - faceCenterY
    let maxTx = camLayer.bounds.width * (zoom - 1.0) / 2.0
    let maxTy = camLayer.bounds.height * (zoom - 1.0) / 2.0
    let tx = min(max(-maxTx, dxNorm * camLayer.bounds.width * zoom), maxTx)
    let ty = min(max(-maxTy, dyNorm * camLayer.bounds.height * zoom), maxTy)
    camLayer.setAffineTransform(
      CGAffineTransform(translationX: tx, y: ty).scaledBy(x: zoom, y: zoom)
    )
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "startCamera":
      startCamera(result: result)
    case "startScreenCapture":
      let args = call.arguments as? [String: Any]
      let windowId = (args?["windowId"] as? NSNumber)?.intValue
      var crop: CGRect? = nil
      if windowId == nil,
         let x = args?["x"] as? Double,
         let y = args?["y"] as? Double,
         let w = args?["w"] as? Double,
         let h = args?["h"] as? Double,
         w > 10, h > 10 {
        crop = CGRect(x: x, y: y, width: w, height: h)
      }
      startScreenCapture(windowId: windowId, cropRect: crop, result: result)
    case "getScreenInfo":
      let cgW = Int(CGDisplayPixelsWide(CGMainDisplayID()))
      let cgH = Int(CGDisplayPixelsHigh(CGMainDisplayID()))
      let cgFallbackWindows: () -> [[String: Any]] = {
        let windowList = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        var list: [[String: Any]] = []
        for win in windowList {
          guard let owner = win[kCGWindowOwnerName as String] as? String,
                let layer = win[kCGWindowLayer as String] as? Int, layer == 0,
                let bounds = win[kCGWindowBounds as String] as? [String: Any],
                let bw = bounds["Width"] as? Double, let bh = bounds["Height"] as? Double,
                bw >= 120, bh >= 120 else { continue }
          if owner == "teleprompter_flutter" || owner == "Teleprompter" { continue }
          let title = (win[kCGWindowName as String] as? String) ?? ""
          let wid = (win[kCGWindowNumber as String] as? Int) ?? 0
          list.append([
            "windowId": wid,
            "owner": owner,
            "title": title.isEmpty ? owner : "\(owner) — \(title)",
            "x": bounds["X"] ?? 0,
            "y": bounds["Y"] ?? 0,
            "w": bw,
            "h": bh,
          ])
        }
        return list
      }
      if #available(macOS 12.3, *) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
          if let content = content {
            let mainDisplay = content.displays.first
            let w = mainDisplay?.width ?? cgW
            let h = mainDisplay?.height ?? cgH
            let myBundle = Bundle.main.bundleIdentifier
            var windows: [[String: Any]] = []
            for win in content.windows {
              guard win.isOnScreen,
                    win.windowLayer == 0,
                    win.frame.width >= 120,
                    win.frame.height >= 120,
                    win.owningApplication?.bundleIdentifier != myBundle else { continue }
              let owner = win.owningApplication?.applicationName ?? "App"
              let title = win.title ?? ""
              windows.append([
                "windowId": Int(win.windowID),
                "owner": owner,
                "title": title.isEmpty ? owner : "\(owner) — \(title)",
                "x": win.frame.origin.x,
                "y": win.frame.origin.y,
                "w": win.frame.width,
                "h": win.frame.height,
              ])
            }
            if windows.isEmpty {
              windows = cgFallbackWindows()
            }
            DispatchQueue.main.async {
              result(["width": w, "height": h, "windows": windows])
            }
          } else {
            let fallback = cgFallbackWindows()
            DispatchQueue.main.async {
              result(["width": cgW, "height": cgH, "windows": fallback])
            }
          }
        }
      } else {
        result(["width": cgW, "height": cgH, "windows": cgFallbackWindows()])
      }
    case "stopCamera":
      isCameraActive = false
      sessionQueue.async { [weak self] in
        self?.session.stopRunning()
        DispatchQueue.main.async {
          self?.updateLayersLayout()
          result(true)
        }
      }
    case "stopScreenCapture":
      isScreenSharing = false
      stopScreenStreamIfNeeded()
      DispatchQueue.main.async { [weak self] in
        self?.updateLayersLayout()
        result(true)
      }
    case "setZoom":
      result(true)
    case "setCameraPip":
      let args = call.arguments as? [String: Any]
      if let rx = args?["rx"] as? Double,
         let ry = args?["ry"] as? Double,
         let rw = args?["rw"] as? Double,
         let rh = args?["rh"] as? Double {
        let w = CGFloat(max(0.08, min(1.0, rw)))
        let h = CGFloat(max(0.06, min(1.0, rh)))
        let x = CGFloat(max(0.0, min(1.0 - w, rx)))
        let y = CGFloat(max(0.0, min(1.0 - h, ry)))
        pipRect = CGRect(x: x, y: y, width: w, height: h)
      }
      DispatchQueue.main.async { [weak self] in
        self?.updateLayersLayout()
      }
      result(true)
    case "setScreenFrame":
      let args = call.arguments as? [String: Any]
      if let rx = args?["rx"] as? Double,
         let ry = args?["ry"] as? Double,
         let rw = args?["rw"] as? Double,
         let rh = args?["rh"] as? Double {
        let w = CGFloat(max(0.12, min(1.0, rw)))
        let h = CGFloat(max(0.08, min(1.0, rh)))
        let x = CGFloat(max(0.0, min(1.0 - w, rx)))
        let y = CGFloat(max(0.0, min(1.0 - h, ry)))
        screenRect = CGRect(x: x, y: y, width: w, height: h)
      }
      if let eq = args?["equalSplit"] as? Bool { isEqualSplit = eq }
      DispatchQueue.main.async { [weak self] in
        self?.updateLayersLayout()
      }
      result(true)
    case "setEqualSplit":
      let args = call.arguments as? [String: Any]
      isEqualSplit = (args?["enabled"] as? Bool) ?? false
      DispatchQueue.main.async { [weak self] in
        self?.updateLayersLayout()
      }
      result(true)
    case "setFitMode":
      let args = call.arguments as? [String: Any]
      let contain = (args?["contain"] as? Bool) ?? true
      previewLayer?.videoGravity = contain ? .resizeAspect : .resizeAspectFill
      screenDisplayLayer?.videoGravity = contain ? .resizeAspect : .resizeAspectFill
      result(true)
    case "openVideoEffects":
      if #available(macOS 13.0, *) {
        DispatchQueue.main.async {
          AVCaptureDevice.showSystemUserInterface(.videoEffects)
        }
        result(true)
      } else {
        result(false)
      }
    case "toggleCenterStage":
      isAutoCenterEnabled = !isAutoCenterEnabled
      if !isAutoCenterEnabled {
        faceCenterX = 0.5
        faceCenterY = 0.5
      }
      if #available(macOS 12.3, *) {
        AVCaptureDevice.centerStageControlMode = .cooperative
        AVCaptureDevice.isCenterStageEnabled = isAutoCenterEnabled
      }
      DispatchQueue.main.async { [weak self] in
        self?.updateLayersLayout()
        result(self?.isAutoCenterEnabled ?? false)
      }
    case "startRecording":
      startRecording(result: result)
    case "stopRecording":
      let args = call.arguments as? [String: Any]
      pendingIsVertical = (args?["isVertical"] as? Bool) ?? false
      stopRecording(result: result)
    case "saveAs":
      let args = call.arguments as? [String: Any]
      if let path = args?["path"] as? String {
        saveFileAs(sourcePath: path, result: result)
      } else {
        result(false)
      }
    case "revealInFinder":
      let args = call.arguments as? [String: Any]
      if let path = args?["path"] as? String {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        result(true)
      } else {
        result(false)
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func saveFileAs(sourcePath: String, result: @escaping FlutterResult) {
    let sourceURL = URL(fileURLWithPath: sourcePath)
    let panel = NSSavePanel()
    panel.nameFieldStringValue = sourceURL.lastPathComponent
    panel.allowedContentTypes = [.mpeg4Movie]
    panel.canCreateDirectories = true
    panel.begin { response in
      guard response == .OK, let destURL = panel.url else {
        result(nil)
        return
      }
      do {
        if FileManager.default.fileExists(atPath: destURL.path) {
          try FileManager.default.removeItem(at: destURL)
        }
        try FileManager.default.copyItem(at: sourceURL, to: destURL)
        result(destURL.path)
      } catch {
        result(FlutterError(code: "SAVE_ERR", message: error.localizedDescription, details: nil))
      }
    }
  }

  private func startCamera(result: @escaping FlutterResult) {
    AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
      guard granted else {
        DispatchQueue.main.async { result(FlutterError(code: "NO_CAM", message: "Sem permissão de câmera", details: nil)) }
        return
      }
      AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
        self?.configureAndStart(result: result)
      }
    }
  }

  private func configureAndStart(result: @escaping FlutterResult) {
    sessionQueue.async { [weak self] in
      guard let self = self else { return }
      self.session.beginConfiguration()
      self.session.sessionPreset = .high

      for input in self.session.inputs {
        self.session.removeInput(input)
      }

      var deviceTypes: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
      if #available(macOS 14.0, *) {
        deviceTypes.append(.external)
        deviceTypes.append(.continuityCamera)
      }
      let allVideoDevices = AVCaptureDevice.DiscoverySession(
        deviceTypes: deviceTypes,
        mediaType: .video,
        position: .unspecified
      ).devices
      let orderedDevices = allVideoDevices.sorted { a, b in
        (a.deviceType == .builtInWideAngleCamera ? 0 : 1) < (b.deviceType == .builtInWideAngleCamera ? 0 : 1)
      }
      let candidates = orderedDevices + (AVCaptureDevice.default(for: .video).map { [$0] } ?? [])

      var addedVideoInput: AVCaptureDeviceInput?
      var lastErr: Error?
      for dev in candidates {
        do {
          let input = try AVCaptureDeviceInput(device: dev)
          if self.session.canAddInput(input) {
            self.session.addInput(input)
            addedVideoInput = input
            break
          }
        } catch {
          lastErr = error
        }
      }
      guard addedVideoInput != nil else {
        self.session.commitConfiguration()
        let msg = lastErr?.localizedDescription ?? "Câmera não encontrada (devices=\(candidates.count))"
        DispatchQueue.main.async { result(FlutterError(code: "NO_DEVICE", message: msg, details: nil)) }
        return
      }

      if let audioDevice = AVCaptureDevice.default(for: .audio),
         let audioInput = try? AVCaptureDeviceInput(device: audioDevice),
         self.session.canAddInput(audioInput) {
        self.session.addInput(audioInput)
      }

      if !self.isConfigured {
        if self.session.canAddOutput(self.movieOutput) {
          self.session.addOutput(self.movieOutput)
        }
        self.cameraVideoOutput.videoSettings = [
          kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        self.cameraVideoOutput.alwaysDiscardsLateVideoFrames = true
        self.cameraVideoOutput.setSampleBufferDelegate(self, queue: self.sessionQueue)
        if self.session.canAddOutput(self.cameraVideoOutput) {
          self.session.addOutput(self.cameraVideoOutput)
        }
        self.cameraAudioOutput.setSampleBufferDelegate(self, queue: self.audioQueue)
        if self.session.canAddOutput(self.cameraAudioOutput) {
          self.session.addOutput(self.cameraAudioOutput)
        }
        self.isConfigured = true
      }

      self.session.commitConfiguration()
      if !self.session.isRunning {
        self.session.startRunning()
      }

      DispatchQueue.main.async {
        self.isCameraActive = true
        if self.previewLayer == nil {
          let layer = AVCaptureVideoPreviewLayer(session: self.session)
          layer.videoGravity = .resizeAspect
          self.previewLayer = layer
        }
        if let container = self.previewContainer, let layer = self.previewLayer {
          layer.removeFromSuperlayer()
          container.layer?.addSublayer(layer)
        }
        self.updateLayersLayout()
        result(true)
      }
    }
  }

  private func stopScreenStreamIfNeeded() {
    if #available(macOS 12.3, *) {
      if let stream = activeStreamObj as? SCStream {
        stream.stopCapture { _ in }
      }
      activeStreamObj = nil
    }
  }

  private func startScreenCapture(windowId: Int?, cropRect: CGRect?, result: @escaping FlutterResult) {
    guard #available(macOS 12.3, *) else {
      result(FlutterError(code: "UNSUPPORTED", message: "ScreenCaptureKit requer macOS 12.3+.", details: nil))
      return
    }
    stopScreenStreamIfNeeded()

    SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
      guard let self = self else { return }
      if let error = error {
        DispatchQueue.main.async {
          result(FlutterError(code: "NO_SCREEN", message: "Erro ao acessar captura de tela: \(error.localizedDescription)", details: nil))
        }
        return
      }
      guard let content = content, let display = content.displays.first else {
        DispatchQueue.main.async {
          result(FlutterError(code: "NO_SCREEN", message: "Nenhum monitor encontrado para captura.", details: nil))
        }
        return
      }

      let filter: SCContentFilter
      var targetW = display.width * 2
      var targetH = display.height * 2
      let config = SCStreamConfiguration()

      if let wid = windowId,
         let win = content.windows.first(where: { Int($0.windowID) == wid }) {
        filter = SCContentFilter(desktopIndependentWindow: win)
        targetW = max(320, Int(win.frame.width) * 2)
        targetH = max(240, Int(win.frame.height) * 2)
      } else {
        let myBundle = Bundle.main.bundleIdentifier
        let ownApps = content.applications.filter { $0.bundleIdentifier == myBundle }
        filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
        if let rect = cropRect {
          let clampedX = max(0.0, min(Double(display.width) - 20.0, rect.origin.x))
          let clampedY = max(0.0, min(Double(display.height) - 20.0, rect.origin.y))
          let clampedW = max(20.0, min(Double(display.width) - clampedX, rect.size.width))
          let clampedH = max(20.0, min(Double(display.height) - clampedY, rect.size.height))
          config.sourceRect = CGRect(x: clampedX, y: clampedY, width: clampedW, height: clampedH)
          targetW = max(320, Int(clampedW) * 2)
          targetH = max(240, Int(clampedH) * 2)
        }
      }

      // Clamp max resolution & keep even dimensions for H.264 encoder
      let maxDim = 2560
      if targetW > maxDim || targetH > maxDim {
        let scale = Double(maxDim) / Double(max(targetW, targetH))
        targetW = Int(Double(targetW) * scale)
        targetH = Int(Double(targetH) * scale)
      }
      targetW = max(2, targetW & ~1)
      targetH = max(2, targetH & ~1)

      self.screenCaptureWidth = targetW
      self.screenCaptureHeight = targetH
      config.width = targetW
      config.height = targetH
      config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
      config.pixelFormat = kCVPixelFormatType_32BGRA
      config.showsCursor = true
      if #available(macOS 13.0, *) {
        config.capturesAudio = true
      }

      let stream = SCStream(filter: filter, configuration: config, delegate: self)
      do {
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.screenQueue)
        if #available(macOS 13.0, *) {
          try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.screenQueue)
        }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "SCREEN_OUT_ERR", message: error.localizedDescription, details: nil))
        }
        return
      }

      self.activeStreamObj = stream
      stream.startCapture { [weak self] startErr in
        DispatchQueue.main.async {
          guard let self = self else { return }
          if let startErr = startErr {
            self.activeStreamObj = nil
            result(FlutterError(code: "NO_SCREEN", message: "Erro ao iniciar captura de tela: \(startErr.localizedDescription)", details: nil))
            return
          }
          self.isScreenSharing = true
          if self.screenDisplayLayer == nil {
            let sLayer = AVSampleBufferDisplayLayer()
            sLayer.videoGravity = .resizeAspect
            self.screenDisplayLayer = sLayer
          }
          if let container = self.previewContainer, let sLayer = self.screenDisplayLayer {
            sLayer.removeFromSuperlayer()
            container.layer?.addSublayer(sLayer)
            if let camLayer = self.previewLayer {
              camLayer.removeFromSuperlayer()
              container.layer?.addSublayer(camLayer)
            }
          }
          self.updateLayersLayout()
          result(true)
        }
      }
    }
  }

  private func startRecording(result: @escaping FlutterResult) {
    if isScreenSharing {
      screenQueue.async { [weak self] in
        guard let self = self else { return }
        if self.isWritingScreen {
          DispatchQueue.main.async { result(true) }
          return
        }
        let outUrl = FileManager.default.temporaryDirectory
          .appendingPathComponent("teleprompter-screen-\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: outUrl)
        do {
          let writer = try AVAssetWriter(outputURL: outUrl, fileType: .mp4)
          let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: self.screenCaptureWidth,
            AVVideoHeightKey: self.screenCaptureHeight,
          ]
          let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
          vInput.expectsMediaDataInRealTime = true
          if writer.canAdd(vInput) { writer.add(vInput) }
          let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: [
              kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
              kCVPixelBufferWidthKey as String: self.screenCaptureWidth,
              kCVPixelBufferHeightKey as String: self.screenCaptureHeight,
            ]
          )

          let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 44100,
            AVEncoderBitRateKey: 128000,
          ]
          let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
          aInput.expectsMediaDataInRealTime = true
          if writer.canAdd(aInput) { writer.add(aInput) }

          writer.startWriting()
          self.assetWriter = writer
          self.videoWriterInput = vInput
          self.pixelBufferAdaptor = adaptor
          self.audioWriterInput = aInput
          self.screenOutputURL = outUrl
          self.writerSessionStarted = false
          self.isWritingScreen = true
          DispatchQueue.main.async { result(true) }
        } catch {
          DispatchQueue.main.async {
            result(FlutterError(code: "REC_ERR", message: error.localizedDescription, details: nil))
          }
        }
      }
      return
    }
    if movieOutput.isRecording {
      result(true)
      return
    }
    let outUrl = FileManager.default.temporaryDirectory
      .appendingPathComponent("teleprompter-\(Int(Date().timeIntervalSince1970)).mp4")
    movieOutput.startRecording(to: outUrl, recordingDelegate: self)
    result(true)
  }

  private func stopRecording(result: @escaping FlutterResult) {
    if isScreenSharing {
      screenQueue.async { [weak self] in
        guard let self = self else { return }
        guard self.isWritingScreen, let writer = self.assetWriter, let outUrl = self.screenOutputURL else {
          DispatchQueue.main.async { result(nil) }
          return
        }
        self.isWritingScreen = false
        self.videoWriterInput?.markAsFinished()
        self.audioWriterInput?.markAsFinished()
        writer.finishWriting { [weak self] in
          guard let self = self else { return }
          self.assetWriter = nil
          self.videoWriterInput = nil
          self.pixelBufferAdaptor = nil
          self.audioWriterInput = nil
          self.writerSessionStarted = false
          if !self.pendingIsVertical {
            DispatchQueue.main.async {
              result(["path": outUrl.path, "savedToPhotos": false])
            }
          } else {
            self.cropToVertical916(inputURL: outUrl) { finalURL in
              DispatchQueue.main.async {
                result(["path": (finalURL ?? outUrl).path, "savedToPhotos": false])
              }
            }
          }
        }
      }
      return
    }
    guard movieOutput.isRecording else {
      result(nil)
      return
    }
    pendingRecordResult = result
    movieOutput.stopRecording()
  }

  func fileOutput(
    _ output: AVCaptureFileOutput,
    didFinishRecordingTo outputFileURL: URL,
    from connections: [AVCaptureConnection],
    error: Error?
  ) {
    if let err = error {
      DispatchQueue.main.async { [weak self] in
        self?.pendingRecordResult?(FlutterError(code: "REC_ERR", message: err.localizedDescription, details: nil))
        self?.pendingRecordResult = nil
      }
      return
    }

    if !pendingIsVertical {
      DispatchQueue.main.async { [weak self] in
        self?.pendingRecordResult?([
          "path": outputFileURL.path,
          "savedToPhotos": false,
        ])
        self?.pendingRecordResult = nil
      }
      return
    }

    // Crop center 9:16 vertical slice natively using AVAssetExportSession
    cropToVertical916(inputURL: outputFileURL) { [weak self] finalURL in
      DispatchQueue.main.async {
        self?.pendingRecordResult?([
          "path": (finalURL ?? outputFileURL).path,
          "savedToPhotos": false,
        ])
        self?.pendingRecordResult = nil
      }
    }
  }

  private func cropToVertical916(inputURL: URL, completion: @escaping (URL?) -> Void) {
    let asset = AVAsset(url: inputURL)
    guard let videoTrack = asset.tracks(withMediaType: .video).first else {
      completion(nil)
      return
    }

    let naturalSize = videoTrack.naturalSize.applying(videoTrack.preferredTransform)
    let srcW = abs(naturalSize.width)
    let srcH = abs(naturalSize.height)
    let targetW = min(srcW, floor(srcH * 9.0 / 16.0))
    let targetH = srcH
    let xOffset: CGFloat
    if isAutoCenterEnabled {
      let desiredCenterX = srcW * faceCenterX
      xOffset = min(max(0.0, desiredCenterX - targetW / 2.0), max(0.0, srcW - targetW))
    } else {
      xOffset = (srcW - targetW) / 2.0
    }

    let composition = AVMutableVideoComposition()
    composition.renderSize = CGSize(width: targetW, height: targetH)
    composition.frameDuration = CMTime(value: 1, timescale: 30)

    let instruction = AVMutableVideoCompositionInstruction()
    instruction.timeRange = CMTimeRange(start: .zero, duration: asset.duration)

    let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
    let translate = CGAffineTransform(translationX: -xOffset, y: 0)
    layerInstruction.setTransform(videoTrack.preferredTransform.concatenating(translate), at: .zero)

    instruction.layerInstructions = [layerInstruction]
    composition.instructions = [instruction]

    let croppedURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("teleprompter-9x16-\(Int(Date().timeIntervalSince1970)).mp4")
    try? FileManager.default.removeItem(at: croppedURL)

    guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
      completion(nil)
      return
    }
    export.outputURL = croppedURL
    export.outputFileType = .mp4
    export.videoComposition = composition
    export.exportAsynchronously {
      if export.status == .completed {
        completion(croppedURL)
      } else {
        completion(nil)
      }
    }
  }
}

@available(macOS 12.3, *)
extension MacCameraManager: SCStreamOutput, SCStreamDelegate {
  func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
    guard CMSampleBufferIsValid(sampleBuffer) else { return }

    if type == .screen {
      if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
         let statusRaw = attachments.first?[.status] as? Int,
         let status = SCFrameStatus(rawValue: statusRaw),
         status != .complete {
        return
      }

      DispatchQueue.main.async { [weak self] in
        guard let sLayer = self?.screenDisplayLayer else { return }
        if #available(macOS 14.0, *) {
          sLayer.sampleBufferRenderer.enqueue(sampleBuffer)
        } else {
          sLayer.enqueue(sampleBuffer)
        }
      }

      if isWritingScreen, let writer = assetWriter, let vInput = videoWriterInput {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !writerSessionStarted {
          writer.startSession(atSourceTime: pts)
          writerSessionStarted = true
        }
        if vInput.isReadyForMoreMediaData {
          camFrameLock.lock()
          let camBuf = isCameraActive ? latestCameraBuffer : nil
          camFrameLock.unlock()

          let isFullScreen = screenRect.width >= 0.99 && screenRect.height >= 0.99
          if (camBuf != nil || !isFullScreen || isEqualSplit),
             let screenBuf = CMSampleBufferGetImageBuffer(sampleBuffer),
             let adaptor = pixelBufferAdaptor,
             let pool = adaptor.pixelBufferPool {
            var outBuf: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outBuf) == kCVReturnSuccess,
               let outBuf = outBuf {
              let rawScreen = CIImage(cvPixelBuffer: screenBuf)
              let bgW = rawScreen.extent.width
              let bgH = rawScreen.extent.height
              func aspectFill(_ src: CIImage, into target: CGRect) -> CIImage {
                let s = max(target.width / max(1.0, src.extent.width), target.height / max(1.0, src.extent.height))
                let sw = src.extent.width * s
                let sh = src.extent.height * s
                let tx = target.origin.x + (target.width - sw) / 2.0 - src.extent.origin.x * s
                let ty = target.origin.y + (target.height - sh) / 2.0 - src.extent.origin.y * s
                return src.transformed(by: CGAffineTransform(scaleX: s, y: s))
                  .transformed(by: CGAffineTransform(translationX: tx, y: ty))
                  .cropped(to: target)
              }
              var baseImage: CIImage
              if isEqualSplit, let camBuf = camBuf {
                let blackCanvas = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: bgW, height: bgH))
                let camRaw = CIImage(cvPixelBuffer: camBuf)
                let gap: CGFloat = 16.0
                if bgH > bgW {
                  let halfH = (bgH - 3.0 * gap) / 2.0
                  let w = bgW - 2.0 * gap
                  let scr = aspectFill(rawScreen, into: CGRect(x: gap, y: gap * 2.0 + halfH, width: w, height: halfH))
                  let cam = aspectFill(camRaw, into: CGRect(x: gap, y: gap, width: w, height: halfH))
                  baseImage = cam.composited(over: scr.composited(over: blackCanvas))
                } else {
                  let halfW = (bgW - 3.0 * gap) / 2.0
                  let h = bgH - 2.0 * gap
                  let scr = aspectFill(rawScreen, into: CGRect(x: gap, y: gap, width: halfW, height: h))
                  let cam = aspectFill(camRaw, into: CGRect(x: gap * 2.0 + halfW, y: gap, width: halfW, height: h))
                  baseImage = cam.composited(over: scr.composited(over: blackCanvas))
                }
                ciContext.render(baseImage, to: outBuf, bounds: CGRect(x: 0, y: 0, width: bgW, height: bgH), colorSpace: CGColorSpaceCreateDeviceRGB())
                adaptor.append(outBuf, withPresentationTime: pts)
              } else {
              if !isFullScreen {
                let blackCanvas = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: bgW, height: bgH))
                let target = CGRect(
                  x: bgW * screenRect.origin.x,
                  y: bgH * (1.0 - screenRect.origin.y - screenRect.height),
                  width: bgW * screenRect.width,
                  height: bgH * screenRect.height
                )
                baseImage = aspectFill(rawScreen, into: target).composited(over: blackCanvas)
              } else {
                baseImage = rawScreen
              }
              if let camBuf = camBuf {
                let camRaw = CIImage(cvPixelBuffer: camBuf)
                let target = CGRect(
                  x: bgW * pipRect.origin.x,
                  y: bgH * (1.0 - pipRect.origin.y - pipRect.height),
                  width: bgW * pipRect.width,
                  height: bgH * pipRect.height
                )
                baseImage = aspectFill(camRaw, into: target).composited(over: baseImage)
              }
              ciContext.render(baseImage, to: outBuf, bounds: CGRect(x: 0, y: 0, width: bgW, height: bgH), colorSpace: CGColorSpaceCreateDeviceRGB())
              adaptor.append(outBuf, withPresentationTime: pts)
              }
            } else {
              vInput.append(sampleBuffer)
            }
          } else {
            vInput.append(sampleBuffer)
          }
        }
      }
    } else if #available(macOS 13.0, *), type == .audio {
      // Áudio da gravação vem do microfone (cameraAudioOutput) para manter consistência.
    }
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    DispatchQueue.main.async { [weak self] in
      self?.isScreenSharing = false
      self?.activeStreamObj = nil
      self?.updateLayersLayout()
    }
  }
}

extension MacCameraManager: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
  func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
    if output === cameraAudioOutput {
      screenQueue.async { [weak self] in
        guard let self = self,
              self.isWritingScreen,
              self.writerSessionStarted,
              let aInput = self.audioWriterInput,
              aInput.isReadyForMoreMediaData else { return }
        aInput.append(sampleBuffer)
      }
      return
    }
    guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
    camFrameLock.lock()
    latestCameraBuffer = pb
    camFrameLock.unlock()

    if isAutoCenterEnabled {
      let now = CACurrentMediaTime()
      if now - lastVisionTime >= 0.14 {
        lastVisionTime = now
        visionQueue.async { [weak self] in
          guard let self = self, self.isAutoCenterEnabled else { return }
          let req = VNDetectFaceRectanglesRequest()
          let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up, options: [:])
          try? handler.perform([req])
          guard let faces = req.results,
                let primary = faces.max(by: { ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height) }) else {
            return
          }
          let box = primary.boundingBox
          let targetX = box.midX
          let targetY = box.midY
          DispatchQueue.main.async {
            guard self.isAutoCenterEnabled else { return }
            let alpha: CGFloat = 0.28
            self.faceCenterX = self.faceCenterX * (1.0 - alpha) + targetX * alpha
            self.faceCenterY = self.faceCenterY * (1.0 - alpha) + targetY * alpha
            if let camLayer = self.previewLayer {
              CATransaction.begin()
              CATransaction.setAnimationDuration(0.14)
              self.applyAutoCenterTransform(to: camLayer)
              CATransaction.commit()
            }
          }
        }
      }
    }
  }
}
