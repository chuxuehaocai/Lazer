import 'dart:io';
import 'dart:typed_data';

import 'audio_engine.dart';
import 'synthetic_wave_pcm.dart';

export 'synthetic_wave_pcm.dart' show SyntheticWaveSpec;

/// Encodes and optionally plays a generated 16-bit PCM WAV without changing
/// the application's normal queue.
class SyntheticWaveAudioService {
  SyntheticWaveAudioService({
    required this.engine,
    this.outputDirectory,
    this.writeFile,
    this.fileName = 'lazer-synthetic-wave.wav',
  }) : assert(
         outputDirectory != null || writeFile != null,
         'provide outputDirectory or writeFile',
       );

  final AudioEngine engine;
  final Directory? outputDirectory;
  final Future<File> Function(String fileName, Uint8List bytes)? writeFile;
  final String fileName;

  /// Builds a complete RIFF/WAVE file containing signed little-endian PCM16.
  static Uint8List encode(SyntheticWaveSpec spec) => encodeSyntheticWave(spec);

  /// Writes the generated WAV through the injected writer or output directory.
  Future<File> write([SyntheticWaveSpec spec = const SyntheticWaveSpec()]) {
    final Uint8List bytes = encode(spec);
    final Future<File> Function(String, Uint8List)? writer = writeFile;
    if (writer != null) return writer(fileName, bytes);
    final Directory? directory = outputDirectory;
    if (directory == null) {
      throw StateError('outputDirectory or writeFile is required');
    }
    return directory
        .create(recursive: true)
        .then(
          (_) => File('${directory.path}${Platform.pathSeparator}$fileName'),
        )
        .then((File file) => file.writeAsBytes(bytes, flush: true));
  }

  /// Writes a fixture and routes it through the supplied [AudioEngine].
  ///
  /// This deliberately uses only the ordinary single-source methods. It does
  /// not replace or append to an application queue.
  Future<File> play([
    SyntheticWaveSpec spec = const SyntheticWaveSpec(),
  ]) async {
    final File file = await write(spec);
    await engine.setUrl(file.uri.toString());
    await engine.play();
    return file;
  }
}
