import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/audio/audio_engine.dart';
import 'package:lazer_nextgen/audio/synthetic_wave_fixture.dart';

class _RecordingEngine implements AudioEngine {
  String? url;
  int playCalls = 0;

  @override
  bool get active => url != null;

  @override
  Duration get position => Duration.zero;

  @override
  Duration? get duration => null;

  @override
  Stream<void> get completed => const Stream<void>.empty();

  @override
  Future<void> setUrl(String value) async => url = value;

  @override
  Future<void> play() async => playCalls++;

  @override
  Future<void> pause() async {}

  @override
  Future<void> seek(Duration position) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> stop() async {}

  @override
  void dispose() {}
}

void main() {
  test('encodes a real PCM16 WAV with harmonics and an envelope', () {
    const SyntheticWaveSpec spec = SyntheticWaveSpec(
      duration: Duration(milliseconds: 100),
      sampleRate: 8000,
      frequencyHz: 200,
      harmonics: <double>[1, .5],
      attack: Duration(milliseconds: 10),
      release: Duration(milliseconds: 20),
    );

    final Uint8List wav = SyntheticWaveAudioService.encode(spec);
    final ByteData data = ByteData.sublistView(wav);
    expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
    expect(String.fromCharCodes(wav.sublist(8, 12)), 'WAVE');
    expect(String.fromCharCodes(wav.sublist(12, 16)), 'fmt ');
    expect(data.getUint16(20, Endian.little), 1);
    expect(data.getUint16(22, Endian.little), 1);
    expect(data.getUint32(24, Endian.little), 8000);
    expect(data.getUint16(34, Endian.little), 16);
    expect(String.fromCharCodes(wav.sublist(36, 40)), 'data');
    expect(data.getUint32(40, Endian.little), 1600);
    expect(wav.length, 1644);

    final List<int> samples = <int>[];
    for (int offset = 44; offset < wav.length; offset += 2) {
      samples.add(data.getInt16(offset, Endian.little));
    }
    expect(samples.first, 0);
    expect(
      samples.sublist(8, 72).any((int sample) => sample.abs() > 100),
      isTrue,
    );
    expect(samples.last, 0);
    expect(samples.every((int sample) => sample.abs() <= 32767), isTrue);
  });

  test(
    'writes through an injected writer and calls the engine directly',
    () async {
      final _RecordingEngine engine = _RecordingEngine();
      String? name;
      Uint8List? written;
      final Directory directory = Directory.systemTemp;
      final SyntheticWaveAudioService service = SyntheticWaveAudioService(
        engine: engine,
        fileName: 'probe.wav',
        writeFile: (String fileName, Uint8List bytes) async {
          name = fileName;
          written = bytes;
          return File('${directory.path}${Platform.pathSeparator}$fileName');
        },
      );

      final File file = await service.play(
        const SyntheticWaveSpec(
          duration: Duration(milliseconds: 20),
          sampleRate: 8000,
          frequencyHz: 200,
          attack: Duration.zero,
          release: Duration.zero,
        ),
      );

      expect(name, 'probe.wav');
      expect(written, isNotNull);
      expect(file.path, endsWith('${Platform.pathSeparator}probe.wav'));
      expect(engine.url, file.uri.toString());
      expect(engine.playCalls, 1);
    },
  );

  test('rejects frequencies whose harmonics would alias', () {
    expect(
      () => SyntheticWaveAudioService.encode(
        const SyntheticWaveSpec(
          sampleRate: 8000,
          frequencyHz: 2500,
          harmonics: <double>[1, 1],
        ),
      ),
      throwsArgumentError,
    );
  });
}
