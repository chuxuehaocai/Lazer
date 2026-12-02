import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

class WasmConsoleView extends StatelessWidget {
  const WasmConsoleView({super.key, required this.uri});
  final Uri uri;

  @override
  Widget build(BuildContext context) => HtmlElementView.fromTagName(
    tagName: 'iframe',
    onElementCreated: (element) {
      (element as web.HTMLIFrameElement)
        ..title = 'Lazer Linux'
        ..allow = 'cross-origin-isolated'
        ..setAttribute('sandbox', 'allow-scripts allow-same-origin')
        ..style.border = '0'
        ..style.width = '100%'
        ..style.height = '100%'
        ..src = uri.toString();
    },
  );
}
