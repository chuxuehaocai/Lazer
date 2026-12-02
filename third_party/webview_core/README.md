Native and web sources from webview_core 1.1.0 (https://pub.dev/packages/webview_core/versions/1.1.0).
License and attribution are in LICENSE and NOTICE.

Lazer limits the binding check to debug mode in IoWebViewBridge._ensureHandlerRegistered.
Without that fix release builds lose navigation decisions, load events, and terminal keyboard focus messages.
