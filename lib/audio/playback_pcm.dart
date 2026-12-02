import 'dart:typed_data';

/// A chronological window of mono PCM from a platform playback tap.
final class PlaybackPcmWindow {
  const PlaybackPcmWindow({required this.samples, required this.sampleRate});

  final Float32List samples;
  final double sampleRate;

  /// Decodes the typed data returned by a player-specific platform channel.
  static PlaybackPcmWindow? fromChannel(Map<Object?, Object?>? value) {
    final samples = value?['samples'];
    final rate = value?['sampleRate'];
    if (samples is! Float32List ||
        samples.isEmpty ||
        rate is! num ||
        !rate.isFinite ||
        rate <= 0) {
      return null;
    }
    return PlaybackPcmWindow(samples: samples, sampleRate: rate.toDouble());
  }
}

/// An asynchronous tap attached to one player and its current source.
abstract interface class PlaybackPcmReader {
  Future<PlaybackPcmWindow?> readAnalysisWindow();
}
