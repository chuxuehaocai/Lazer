import Cocoa
import FlutterMacOS
import desktop_multi_window
import file_selector_macos
import screen_retriever_macos
import window_manager

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    LazerAppleAnalysisPlugin.register(
      with: flutterViewController.registrar(forPlugin: "LazerAppleAnalysis"))

    FlutterMultiWindowPlugin.setOnWindowCreatedCallback { controller in
      FileSelectorPlugin.register(with: controller.registrar(forPlugin: "FileSelectorPlugin"))
      WindowManagerPlugin.register(
        with: controller.registrar(forPlugin: "WindowManagerPlugin"))
      ScreenRetrieverMacosPlugin.register(
        with: controller.registrar(forPlugin: "ScreenRetrieverMacosPlugin"))
    }

    super.awakeFromNib()
  }
}
