import 'dart:io';
import '../network/credentials_vault.dart';
import '../storage/app_storage.dart';

final _vault = NetworkCredentialsVault(
  supportDirectory: () async =>
      Directory('${(await appSupportDirectory()).path}/ritsu'),
);
Future<String> readRitsuKey(String id) async {
  await _vault.load();
  return _vault.secretFor(id) ?? '';
}

Future<void> saveRitsuKey(String id, String key) => _vault.put(id, key);
