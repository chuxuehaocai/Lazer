final _keys = <String, String>{};
Future<String> readRitsuKey(String id) async => _keys[id] ?? '';
Future<void> saveRitsuKey(String id, String key) async {
  _keys[id] = key;
}
