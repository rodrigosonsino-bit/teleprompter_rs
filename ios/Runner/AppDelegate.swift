import AVFoundation
import Flutter
import Photos
import ReplayKit
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var cameraManager: IOSCameraManager?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "NativeCameraPlugin") {
      let manager = IOSCameraManager(messenger: registrar.messenger())
      self.cameraManager = manager
      let factory = IOSCameraPlatformViewFactory(manager: manager)
      registrar.register(factory, withId: "com.sonsino/native_camera_view")
    }
  }
}

final class IOSCameraPlatformViewFactory: NSObject, FlutterPlatformViewFactory {
  private let manager: IOSCameraManager

  init(manager: IOSCameraManager) {
    self.manager = manager
    super.init()
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    return FlutterStandardMessageCodec.sharedInstance()
  }

  func create(
    withFrame frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> FlutterPlatformView {
    return manager.createPlatformView(frame: frame)
  }
}

final class IOSCameraPreviewUIView: UIView {
  var previewLayer: AVCaptureVideoPreviewLayer?

  override func layoutSubviews() {
    super.layoutSubviews()
    previewLayer?.frame = bounds
  }
}

final class IOSCameraPlatformViewWrapper: NSObject, FlutterPlatformView {
  private let uiView: UIView

  init(uiView: UIView) {
    self.uiView = uiView
    super.init()
  }

  func view() -> UIView {
    return uiView
  }
}

final class IOSCameraManager: NSObject, AVCaptureFileOutputRecordingDelegate {
  private let containerView = IOSCameraPreviewUIView(frame: .zero)
  private let channel: FlutterMethodChannel
  private let session = AVCaptureSession()
  private let sessionQueue = DispatchQueue(label: "com.sonsino.ios.camera.session")
  private let movieOutput = AVCaptureMovieFileOutput()
  private var previewLayer: AVCaptureVideoPreviewLayer?
  private var videoDevice: AVCaptureDevice?
  private var pendingRecordResult: FlutterResult?
  private var isConfigured = false
  private var bonjourDiscovery: BonjourServerDiscovery?

  init(messenger: FlutterBinaryMessenger) {
    self.channel = FlutterMethodChannel(name: "com.sonsino/native_camera", binaryMessenger: messenger)
    super.init()
    self.containerView.backgroundColor = .black

    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }

    let center = CFNotificationCenterGetDarwinNotifyCenter()
    let observer = Unmanaged.passUnretained(self).toOpaque()
    CFNotificationCenterAddObserver(
      center,
      observer,
      { _, observer, _, _, _ in
        guard let observer = observer else { return }
        let mgr = Unmanaged<IOSCameraManager>.fromOpaque(observer).takeUnretainedValue()
        mgr.savePendingBroadcastIfAny(completion: nil)
      },
      "com.sonsino.teleprompterFlutter.broadcastDone" as CFString,
      nil,
      .deliverImmediately
    )
    CFNotificationCenterAddObserver(
      center,
      observer,
      { _, observer, _, _, _ in
        guard let observer = observer else { return }
        let mgr = Unmanaged<IOSCameraManager>.fromOpaque(observer).takeUnretainedValue()
        DispatchQueue.main.async {
          mgr.channel.invokeMethod("onBroadcastStarted", arguments: nil)
        }
      },
      "com.sonsino.teleprompterFlutter.broadcastStarted" as CFString,
      nil,
      .deliverImmediately
    )

    NotificationCenter.default.addObserver(
      forName: UIScreen.capturedDidChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      if UIScreen.main.isCaptured {
        self?.channel.invokeMethod("onBroadcastStarted", arguments: nil)
      }
    }
  }

  func createPlatformView(frame: CGRect) -> FlutterPlatformView {
    containerView.frame = frame
    return IOSCameraPlatformViewWrapper(uiView: containerView)
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "startCamera":
      let args = call.arguments as? [String: Any]
      let useFront = (args?["useFront"] as? Bool) ?? true
      startCamera(useFront: useFront, result: result)
    case "stopCamera":
      sessionQueue.async { [weak self] in
        self?.session.stopRunning()
        DispatchQueue.main.async { result(true) }
      }
    case "setZoom":
      let args = call.arguments as? [String: Any]
      let zoom = (args?["zoom"] as? Double) ?? 1.0
      setZoom(zoom)
      result(true)
    case "setFitMode":
      let args = call.arguments as? [String: Any]
      let contain = (args?["contain"] as? Bool) ?? true
      previewLayer?.videoGravity = contain ? .resizeAspect : .resizeAspectFill
      result(true)
    case "openVideoEffects":
      if #available(iOS 16.0, *) {
        DispatchQueue.main.async {
          AVCaptureDevice.showSystemUserInterface(.videoEffects)
        }
        result(true)
      } else {
        result(false)
      }
    case "setExposureBias":
      let args = call.arguments as? [String: Any]
      let bias = Float((args?["bias"] as? Double) ?? 0.0)
      if let dev = videoDevice {
        let clamped = max(dev.minExposureTargetBias, min(bias, dev.maxExposureTargetBias))
        try? dev.lockForConfiguration()
        dev.setExposureTargetBias(clamped, completionHandler: nil)
        dev.unlockForConfiguration()
      }
      result(true)
    case "startRecording":
      startRecording(result: result)
    case "stopRecording":
      stopRecording(result: result)
    case "startScreenBroadcast":
      startScreenBroadcast(result: result)
    case "checkBroadcastVideo":
      checkBroadcastVideo(result: result)
    case "isScreenCaptured":
      var captured = UIScreen.main.isCaptured
      if !captured, let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
        captured = scene.screen.isCaptured
      }
      result(captured)
    case "discoverServer":
      let discovery = BonjourServerDiscovery()
      self.bonjourDiscovery = discovery
      discovery.discover { [weak self] hostPort in
        DispatchQueue.main.async {
          self?.bonjourDiscovery = nil
          result(hostPort)
        }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func startCamera(useFront: Bool, result: @escaping FlutterResult) {
    AVCaptureDevice.requestAccess(for: .video) { [weak self] videoGranted in
      guard videoGranted else {
        DispatchQueue.main.async { result(FlutterError(code: "NO_CAM", message: "Sem permissão de câmera", details: nil)) }
        return
      }
      AVCaptureDevice.requestAccess(for: .audio) { [weak self] audioGranted in
        guard audioGranted else {
          DispatchQueue.main.async { result(FlutterError(code: "NO_MIC", message: "Sem permissão de microfone", details: nil)) }
          return
        }
        self?.configureAndStartSession(useFront: useFront, result: result)
      }
    }
  }

  private func configureAndStartSession(useFront: Bool, result: @escaping FlutterResult) {
    sessionQueue.async { [weak self] in
      guard let self = self else { return }

      let audioSession = AVAudioSession.sharedInstance()
      try? audioSession.setCategory(.playAndRecord, mode: .videoRecording, options: [.defaultToSpeaker, .allowBluetooth])
      try? audioSession.setActive(true)

      self.session.beginConfiguration()
      self.session.sessionPreset = .high
      self.session.automaticallyConfiguresApplicationAudioSession = false

      for input in self.session.inputs {
        self.session.removeInput(input)
      }

      let position: AVCaptureDevice.Position = useFront ? .front : .back
      guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
        ?? AVCaptureDevice.default(for: .video) else {
        self.session.commitConfiguration()
        DispatchQueue.main.async { result(FlutterError(code: "NO_DEVICE", message: "Câmera não encontrada", details: nil)) }
        return
      }
      self.videoDevice = device

      if let videoInput = try? AVCaptureDeviceInput(device: device), self.session.canAddInput(videoInput) {
        self.session.addInput(videoInput)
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
        self.isConfigured = true
      }

      self.session.commitConfiguration()
      if !self.session.isRunning {
        self.session.startRunning()
      }

      DispatchQueue.main.async {
        if self.previewLayer == nil {
          let layer = AVCaptureVideoPreviewLayer(session: self.session)
          layer.videoGravity = .resizeAspect
          layer.frame = self.containerView.bounds
          self.containerView.layer.addSublayer(layer)
          self.containerView.previewLayer = layer
          self.previewLayer = layer
        }
        result(true)
      }
    }
  }

  private func setZoom(_ zoom: Double) {
    guard let device = videoDevice else { return }
    let clamped = max(1.0, min(CGFloat(zoom), min(device.activeFormat.videoMaxZoomFactor, 4.0)))
    try? device.lockForConfiguration()
    device.videoZoomFactor = clamped
    device.unlockForConfiguration()
  }

  private func startRecording(result: @escaping FlutterResult) {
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

    PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
      if status == .authorized || status == .limited {
        PHPhotoLibrary.shared().performChanges({
          PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: outputFileURL)
        }) { saved, _ in
          DispatchQueue.main.async {
            self?.pendingRecordResult?([
              "path": outputFileURL.path,
              "savedToPhotos": saved,
            ])
            self?.pendingRecordResult = nil
          }
        }
      } else {
        DispatchQueue.main.async {
          self?.pendingRecordResult?([
            "path": outputFileURL.path,
            "savedToPhotos": false,
          ])
          self?.pendingRecordResult = nil
        }
      }
    }
  }

  private func startScreenBroadcast(result: @escaping FlutterResult) {
    PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in }
    DispatchQueue.main.async {
      let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
      picker.preferredExtension = "com.sonsino.teleprompterFlutter.BroadcastUpload"
      picker.showsMicrophoneButton = true
      picker.isHidden = true
      if let window = UIApplication.shared.connectedScenes
        .compactMap({ $0 as? UIWindowScene })
        .flatMap({ $0.windows })
        .first(where: { $0.isKeyWindow }) {
        window.addSubview(picker)
        for sub in picker.subviews {
          if let btn = sub as? UIButton {
            btn.sendActions(for: .touchUpInside)
            break
          }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
          picker.removeFromSuperview()
        }
      }
      result(true)
    }
  }

  private func checkBroadcastVideo(result: @escaping FlutterResult) {
    savePendingBroadcastIfAny { saved in
      DispatchQueue.main.async {
        result(["saved": saved])
      }
    }
  }

  func savePendingBroadcastIfAny(completion: ((Bool) -> Void)?) {
    let appGroup = "group.com.sonsino.teleprompterFlutter"
    let defaults = UserDefaults(suiteName: appGroup)
    var targetURL: URL?
    if let path = defaults?.string(forKey: "lastBroadcastPath"),
       FileManager.default.fileExists(atPath: path) {
      targetURL = URL(fileURLWithPath: path)
    } else if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup),
              let files = try? FileManager.default.contentsOfDirectory(at: container, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles) {
      targetURL = files.filter { $0.pathExtension.lowercased() == "mp4" }.first
    }
    guard let fileURL = targetURL else {
      completion?(false)
      return
    }
    PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
      if status == .authorized || status == .limited {
        PHPhotoLibrary.shared().performChanges({
          PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
        }) { saved, _ in
          if saved {
            try? FileManager.default.removeItem(at: fileURL)
            defaults?.removeObject(forKey: "lastBroadcastPath")
            defaults?.synchronize()
            DispatchQueue.main.async {
              self.channel.invokeMethod("onBroadcastSaved", arguments: true)
            }
          }
          completion?(saved)
        }
      } else {
        completion?(false)
      }
    }
  }
}

final class BonjourServerDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
  private let browser = NetServiceBrowser()
  private var resolvingService: NetService?
  private var completion: ((String?) -> Void)?
  private var timeoutTimer: Timer?

  func discover(timeout: TimeInterval = 3.5, completion: @escaping (String?) -> Void) {
    self.completion = completion
    DispatchQueue.main.async {
      self.timeoutTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
        self?.finish(with: nil)
      }
      self.browser.delegate = self
      self.browser.searchForServices(ofType: "_teleprompter._tcp.", inDomain: "local.")
    }
  }

  func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
    guard resolvingService == nil else { return }
    resolvingService = service
    service.delegate = self
    service.resolve(withTimeout: 3.0)
  }

  func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
    finish(with: nil)
  }

  func netServiceDidResolveAddress(_ sender: NetService) {
    if let addresses = sender.addresses {
      for data in addresses {
        if let ip = extractIPv4(from: data) {
          finish(with: "\(ip):\(sender.port)")
          return
        }
      }
    }
    if let hostName = sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: ".")), !hostName.isEmpty {
      finish(with: "\(hostName):\(sender.port)")
    } else {
      finish(with: nil)
    }
  }

  func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
    finish(with: nil)
  }

  private func extractIPv4(from data: Data) -> String? {
    return data.withUnsafeBytes { ptr -> String? in
      guard let base = ptr.baseAddress else { return nil }
      let sa = base.assumingMemoryBound(to: sockaddr.self).pointee
      guard sa.sa_family == UInt8(AF_INET) else { return nil }
      var addr = base.assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
      var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
      return String(cString: buffer)
    }
  }

  private func finish(with result: String?) {
    timeoutTimer?.invalidate()
    timeoutTimer = nil
    browser.stop()
    resolvingService?.stop()
    resolvingService = nil
    let cb = completion
    completion = nil
    cb?(result)
  }
}
