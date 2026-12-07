import Flutter
import ImageIO
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var exportDelegate: LanChatFileExport?
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "LanChatPhotos") else { return }
    let photos = FlutterMethodChannel(name: "lanchat/photos", binaryMessenger: registrar.messenger())
    photos.setMethodCallHandler { [weak self] call, result in
      if call.method == "exportFile" {
        let sceneWindow = UIApplication.shared.connectedScenes
          .compactMap { $0 as? UIWindowScene }
          .first { $0.activationState == .foregroundActive }?.windows.first { $0.isKeyWindow }
        guard let self = self, self.exportDelegate == nil, let path = call.arguments as? String,
              let view = sceneWindow?.rootViewController ?? registrar.viewController else {
          result(FlutterError(code: "FILE_EXPORT", message: "Cannot open the Files picker", details: nil))
          return
        }
        let url = URL(fileURLWithPath: path)
        let picker: UIDocumentPickerViewController
        if #available(iOS 14.0, *) {
          picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        } else {
          picker = UIDocumentPickerViewController(url: url, in: .exportToService)
        }
        let delegate = LanChatFileExport { [weak self] saved in
          self?.exportDelegate = nil
          result(saved)
        }
        self.exportDelegate = delegate
        picker.delegate = delegate
        var presenter = view
        while let current = presenter.presentedViewController { presenter = current }
        presenter.present(picker, animated: true)
        picker.presentationController?.delegate = delegate
        return
      }
      guard call.method == "toJpeg" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let input = call.arguments as? FlutterStandardTypedData, input.data.count <= 32 * 1024 * 1024 else {
        result(FlutterError(code: "PHOTO_INPUT", message: "Invalid photo data", details: nil))
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        let jpeg = autoreleasepool { compatibleJpeg(input.data) }
        DispatchQueue.main.async {
          if let jpeg = jpeg {
            result(FlutterStandardTypedData(bytes: jpeg))
          } else {
            result(FlutterError(code: "PHOTO_CONVERSION", message: "Could not convert this photo", details: nil))
          }
        }
      }
    }
  }
}

private final class LanChatFileExport: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
  private var finish: ((Bool) -> Void)?
  init(finish: @escaping (Bool) -> Void) { self.finish = finish }
  private func complete(_ saved: Bool) {
    let callback = finish
    finish = nil
    callback?(saved)
  }
  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    complete(!urls.isEmpty)
  }
  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { complete(false) }
  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { complete(false) }
}

private func compatibleJpeg(_ data: Data) -> Data? {
  guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
    return nil
  }
  let options: [CFString: Any] = [
    kCGImageSourceCreateThumbnailFromImageAlways: true,
    kCGImageSourceCreateThumbnailWithTransform: true,
    kCGImageSourceThumbnailMaxPixelSize: 4096,
  ]
  let primaryIndex = CGImageSourceGetPrimaryImageIndex(source)
  guard let image = CGImageSourceCreateThumbnailAtIndex(source, primaryIndex, options as CFDictionary) else {
    return nil
  }
  for quality in [0.90, 0.78, 0.62] {
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, "public.jpeg" as CFString, 1, nil) else {
      return nil
    }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    if CGImageDestinationFinalize(destination), output.length <= 8 * 1024 * 1024 {
      return output as Data
    }
  }
  return nil
}
