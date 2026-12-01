enum PlaybackRetryKind { track, rejectedSource, station }

/// A terminal playback attempt. The UI gets a translation key and an optional
/// status, never the decoder exception, stream address or request headers.
class PlaybackFailureEvent {
  const PlaybackFailureEvent({
    required this.id,
    required this.sourceGeneration,
    required this.trackId,
    required this.trackTitle,
    required this.message,
    required this.position,
    this.httpStatus,
    this.retryKind = PlaybackRetryKind.track,
  });

  final int id;
  final int sourceGeneration;
  final String trackId;
  final String trackTitle;
  final String message;
  final Duration position;
  final int? httpStatus;
  final PlaybackRetryKind retryKind;

  // A plugin may use its stream URL as a fallback title, or accidentally put
  // request metadata here. In that case omit the title rather than echo it.
  static final _requestData = RegExp(
    r'[\r\n]|://|[?&][\w.-]+=|\b(?:authorization|cookie|referer|origin|'
    r'user-agent|x-[\w-]+)\s*[:=]',
    caseSensitive: false,
  );

  static String displayTitle(String title) =>
      _requestData.hasMatch(title) ? '' : title.trim();

  // Native transports sometimes supply only a message. Only accept an
  // explicitly labelled HTTP status, not a port, OSStatus, or codec error.
  static final _httpStatus = RegExp(
    r'\b(?:HTTP(?:/\d(?:\.\d)?)?(?:\s+(?:error|status(?:\s*code)?))?'
    r'|status\s*code|response\s+code|server\s+returned)'
    r'(?:\s*[:=]\s*|\s+)([45]\d\d)\b',
    caseSensitive: false,
  );
  static final _url = RegExp(r'https?://\S+', caseSensitive: false);

  static int? statusIn(String diagnostic) {
    final status = _httpStatus
        .firstMatch(diagnostic.replaceAll(_url, ''))
        ?.group(1);
    return status == null ? null : int.parse(status);
  }
}
