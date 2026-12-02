import 'package:flutter/material.dart';

import '../data/models.dart';
import '../state/app_state.dart';
import '../theme/apple_design.dart';
import 'apple_like_waves.dart';

/// Use the playing slot in the same ordered collection. Other collections show
/// the first occurrence of the playing song.
int currentTrackIndex(AppState state, List<Track> tracks) {
  final id = state.current?.id;
  if (id == null) return -1;
  final first = tracks.indexWhere((track) => track.id == id);
  final slot = state.queueIndex;
  if (first < 0 ||
      slot <= first ||
      slot >= tracks.length ||
      tracks[slot].id != id) {
    return first;
  }

  // Only a second matching occurrence needs the queue to disambiguate it.
  final queue = state.queue;
  if (identical(queue, tracks)) return slot;
  if (queue.length != tracks.length) return first;
  for (var i = 0; i < tracks.length; i++) {
    if (tracks[i].id != queue[i].id) return first;
  }
  return slot;
}

/// Share the queue comparison across visible rows, including duplicate tracks.
bool Function(int) currentTrackMatcher(AppState? state, List<Track> tracks) {
  final id = state?.current?.id;
  if (state == null || id == null) return (_) => false;
  late final currentIndex = currentTrackIndex(state, tracks);
  return (index) => tracks[index].id == id && index == currentIndex;
}

/// Playback mark for a dedicated list column beside the artwork.
class CurrentTrackIndicator extends StatelessWidget {
  const CurrentTrackIndicator({super.key, required this.state});

  final AppState state;

  static CurrentTrackIndicator? Function(int) forList(
    AppState? state,
    List<Track> tracks,
  ) {
    if (state == null) return (_) => null;
    final isCurrent = currentTrackMatcher(state, tracks);
    return (index) =>
        isCurrent(index) ? CurrentTrackIndicator(state: state) : null;
  }

  @override
  Widget build(BuildContext context) => Center(
    widthFactor: 1,
    heightFactor: 1,
    child: SizedBox(
      width: 20,
      child: AppleLikeWaves(
        state: state,
        height: 16,
        bandCount: 3,
        color: AppleSemanticColors.of(context).accent,
      ),
    ),
  );
}
