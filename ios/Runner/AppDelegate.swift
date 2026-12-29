import UIKit
import VisionKit
import Vision
import AVFoundation
import Flutter
import flutter_local_notifications

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var hdScanResult: FlutterResult?
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    let controller: FlutterViewController = window?.rootViewController as! FlutterViewController

    FlutterLocalNotificationsPlugin.setPluginRegistrantCallback { (registry) in
      GeneratedPluginRegistrant.register(with: registry)
    }

    if #available(iOS 10.0, *) {
      UNUserNotificationCenter.current().delegate = self as UNUserNotificationCenterDelegate
    }

    // 用于获取系统代理配置的 MethodChannel
    let methodChannel = FlutterMethodChannel(name: "com.github.pacalini.pica_comic/proxy", binaryMessenger: controller.binaryMessenger)
    methodChannel.setMethodCallHandler { [weak self] (call: FlutterMethodCall, result: @escaping FlutterResult) -> Void in
        if let proxySettings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as NSDictionary?,
           let enabled = proxySettings.object(forKey: kCFNetworkProxiesHTTPEnable) as? NSNumber,
           enabled.boolValue,
           let host = proxySettings.object(forKey: kCFNetworkProxiesHTTPProxy) as? String,
           !host.isEmpty,
           let port = proxySettings.object(forKey: kCFNetworkProxiesHTTPPort) as? NSNumber,
           (1...65535).contains(port.intValue) {
            let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            result("\(address):\(port.intValue)")
        } else {
            result("")
        }
    }

    // 用于设置屏幕常亮的 MethodChannel
    let channel2 = FlutterMethodChannel(name: "com.github.pacalini.pica_comic/keepScreenOn", binaryMessenger: controller.binaryMessenger)
    channel2.setMethodCallHandler { (call: FlutterMethodCall, result: FlutterResult) in
      if call.method == "set" {
        let screenOn = true // 设置屏幕常亮
        UIApplication.shared.isIdleTimerDisabled = screenOn
      } else {
        let screenOn = false // 设置屏幕不常亮
        UIApplication.shared.isIdleTimerDisabled = screenOn
      }
      result(nil)
    }

    // 用于监听音量键的 MethodChannel
    let volumeChannel = FlutterEventChannel(name: "com.github.pacalini.pica_comic/volume", binaryMessenger: controller.binaryMessenger)
    volumeChannel.setStreamHandler(VolumeStreamHandler())

    let hd = FlutterMethodChannel(name: "pica/hd", binaryMessenger: controller.binaryMessenger)
    hd.setMethodCallHandler { [weak self, weak controller] call, result in
      if call.method == "scan" {
        guard #available(iOS 16.0, *), let owner = self, let view = controller,
              DataScannerViewController.isSupported, owner.hdScanResult == nil
        else { result(nil); return }
        AVCaptureDevice.requestAccess(for: .video) { granted in
          DispatchQueue.main.async {
            guard granted, DataScannerViewController.isAvailable,
                  view.presentedViewController == nil, owner.hdScanResult == nil
            else { result(nil); return }
            let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])])
            scanner.delegate = owner
            scanner.title = "扫描电脑上的 Pica HD 配对码"
            scanner.navigationItem.leftBarButtonItem = UIBarButtonItem(
              barButtonSystemItem: .cancel, target: owner, action: #selector(AppDelegate.cancelHdScan))
            let nav = UINavigationController(rootViewController: scanner)
            nav.modalPresentationStyle = .fullScreen
            owner.hdScanResult = result
            view.present(nav, animated: true) {
              do { try scanner.startScanning() } catch { owner.cancelHdScan() }
            }
          }
        }
        return
      }
      guard call.method == "available" else { result(FlutterMethodNotImplemented); return }
      do {
        let attrs = try FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
        result(attrs[.systemFreeSize] as? NSNumber)
      } catch {
        result(FlutterError(code: "space", message: "Cannot read free space", details: nil))
      }
    }
    GeneratedPluginRegistrant.register(with: self)
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}

class VolumeStreamHandler: NSObject, FlutterStreamHandler {
  private var eventSink: FlutterEventSink?

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    eventSink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    eventSink = nil
    return nil
  }
}
@available(iOS 16.0, *)
extension AppDelegate: DataScannerViewControllerDelegate {
  @objc func cancelHdScan() { finishHdScan(nil) }

  private func finishHdScan(_ text: String?) {
    guard let callback = hdScanResult else { return }
    hdScanResult = nil
    window?.rootViewController?.dismiss(animated: true) { callback(text) }
  }

  func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                   allItems: [RecognizedItem]) {
    for item in addedItems {
      if case .barcode(let code) = item, let text = code.payloadStringValue {
        scanner.stopScanning()
        finishHdScan(text)
        return
      }
    }
  }

  func dataScanner(_ scanner: DataScannerViewController,
                   becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
    cancelHdScan()
  }
}
