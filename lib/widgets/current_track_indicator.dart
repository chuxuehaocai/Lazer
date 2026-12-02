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

/// The leading playback mark shared by song lists and the queue.
class CurrentTrackIndicator extends StatelessWidget {
  const CurrentTrackIndicator({super.key, required this.state});

  final AppState state;

  /// Share this lookup across row builders. Only a visible matching ID needs
  /// the collection scan, even if the sliver builds many duplicate rows.
  static CurrentTrackIndicator? Function(int) forList(
    AppState? state,
    List<Track> tracks,
  ) {
    final id = state?.current?.id;
    if (state == null || id == null) return (_) => null;
    late final currentIndex = currentTrackIndex(state, tracks);
    return (index) => tracks[index].id == id && index == currentIndex
        ? CurrentTrackIndicator(state: state)
        : null;
  }

  Widget overArtwork(BuildContext context, Widget artwork) => Stack(
    alignment: Alignment.center,
    children: [
      artwork,
      DecoratedBox(
        decoration: BoxDecoration(
          color: AppleSemanticColors.of(context).groupedBackground,
          borderRadius: BorderRadius.circular(5),
        ),
        child: Padding(padding: const EdgeInsets.all(3), child: this),
      ),
    ],
  );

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
