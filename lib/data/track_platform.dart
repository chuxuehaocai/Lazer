import '../gateway/music_models.dart';
import 'models.dart';

/// Catalogue identity survives downloads, account switches and statistics restores.
String trackPlatform(Track track) {
  final id = MusicId.tryParse(track.id);
  if (id != null && id.kind == MusicEntityKind.song) {
    return 'provider/${id.provider}';
  }
  for (final kind in ['local', 'network', 'radio', 'podcast']) {
    if (track.id.startsWith('$kind:')) return kind;
  }
  return 'unknown';
}

String trackPlatformLabel(String key, Map<String, String> providers) {
  if (key.startsWith('provider/')) {
    final id = key.substring('provider/'.length);
    return providers[id] ?? id;
  }
  return switch (key) {
    'local' => '本地音乐', // i18n:key
    'network' => '网络音乐', // i18n:key
    'radio' => '网络电台', // i18n:key
    'podcast' => '播客', // i18n:key
    _ => '未知来源', // i18n:key
  };
}
