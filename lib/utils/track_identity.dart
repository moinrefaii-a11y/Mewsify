import '../data/models/track.dart';

/// Maximum number of tracks accepted in a playlist transfer or repository
/// update.
const int maxPlaylistTrackCount = 1000;

/// Canonical metadata identity used when a source video id is unavailable.
final class TrackIdentity {
  const TrackIdentity({required this.title, required this.artist});

  factory TrackIdentity.fromTrack(Track track) => TrackIdentity(
        title: canonicalNormalizedTitle(track.title),
        artist: canonicalNormalizedArtist(track.artist),
      );

  final String title;
  final String artist;

  bool get isComplete => title.isNotEmpty && artist.isNotEmpty;

  String get canonicalKey => '$title\u0000$artist';

  @override
  bool operator ==(Object other) =>
      other is TrackIdentity && title == other.title && artist == other.artist;

  @override
  int get hashCode => Object.hash(title, artist);
}

/// A reusable membership index for order-preserving deduplication with the
/// exact matching behavior of [tracksEquivalent].
///
/// Call [addIfAbsent] while iterating tracks in input order to retain the first
/// equivalent track. Video ids use direct lookup. Complete canonical metadata
/// is partitioned into duration buckets, so only the matching bucket and its
/// neighbors need exact millisecond checks.
final class TrackIdentityIndex {
  TrackIdentityIndex({
    Iterable<Track> tracks = const [],
    this.durationTolerance = trackIdentityDurationTolerance,
  }) {
    if (durationTolerance.isNegative) {
      throw ArgumentError.value(
        durationTolerance,
        'durationTolerance',
        'must not be negative',
      );
    }
    addAll(tracks);
  }

  final Duration durationTolerance;
  final Set<String> _videoIds = <String>{};
  final Map<TrackIdentity, Map<int, Set<int>>> _metadataDurations = {};

  bool containsEquivalent(Track track) {
    final videoId = track.sourceVideoId.trim();
    if (videoId.isNotEmpty && _videoIds.contains(videoId)) return true;

    final identity = canonicalTrackIdentity(track);
    final durationMs = track.duration.inMilliseconds;
    if (!identity.isComplete || durationMs <= 0) return false;

    final buckets = _metadataDurations[identity];
    if (buckets == null) return false;
    final toleranceMs = durationTolerance.inMilliseconds;
    if (toleranceMs == 0) {
      return buckets[durationMs]?.contains(durationMs) ?? false;
    }

    final bucket = durationMs ~/ toleranceMs;
    for (var candidateBucket = bucket - 1;
        candidateBucket <= bucket + 1;
        candidateBucket++) {
      final candidates = buckets[candidateBucket];
      if (candidates == null) continue;
      for (final candidateDurationMs in candidates) {
        if ((candidateDurationMs - durationMs).abs() <= toleranceMs) {
          return true;
        }
      }
    }
    return false;
  }

  /// Adds [track] to the index and returns false when an equivalent track was
  /// already indexed.
  bool addIfAbsent(Track track) {
    if (containsEquivalent(track)) return false;
    add(track);
    return true;
  }

  void add(Track track) {
    final videoId = track.sourceVideoId.trim();
    if (videoId.isNotEmpty) _videoIds.add(videoId);

    final identity = canonicalTrackIdentity(track);
    final durationMs = track.duration.inMilliseconds;
    if (!identity.isComplete || durationMs <= 0) return;

    final toleranceMs = durationTolerance.inMilliseconds;
    final bucket = toleranceMs == 0 ? durationMs : durationMs ~/ toleranceMs;
    final buckets = _metadataDurations.putIfAbsent(identity, () => {});
    buckets.putIfAbsent(bucket, () => <int>{}).add(durationMs);
  }

  void addAll(Iterable<Track> tracks) {
    for (final track in tracks) {
      add(track);
    }
  }
}

/// Produces a stable, case- and punctuation-insensitive identity component.
///
/// Meaningful words such as "live", "remix", and featured artists are retained
/// so distinct versions of a track are not accidentally treated as equivalent.
String normalizeTrackIdentityPart(String value) {
  var normalized = value.trim().toLowerCase();
  for (final entry in _accentGroups.entries) {
    for (final accent in entry.value.split('')) {
      normalized = normalized.replaceAll(accent, entry.key);
    }
  }
  normalized = normalized.replaceAll(RegExp(r'[\u0300-\u036f]'), '');
  normalized = normalized.replaceAll(_identitySeparators, ' ');
  return normalized.trim().replaceAll(RegExp(r'\s+'), ' ');
}

/// Canonical title component used by [TrackIdentity].
///
/// Only presentation-only decorations are removed. Version-defining labels
/// such as "live", "remix", and "acoustic" remain part of the identity.
String canonicalNormalizedTitle(String title) {
  final withoutPresentationDecorations = title.replaceAllMapped(
    _titleDecoration,
    (match) => _isPresentationDecoration(
      match.group(1) ?? match.group(2) ?? '',
    )
        ? ' '
        : match[0]!,
  );
  return normalizeTrackIdentityPart(withoutPresentationDecorations);
}

bool _isPresentationDecoration(String value) {
  final decoration = normalizeTrackIdentityPart(value);
  if (_versionDefiningDecoration.hasMatch(decoration)) return false;
  return _presentationDecoration.hasMatch(decoration) ||
      _remasterDecoration.hasMatch(decoration);
}

/// Canonical artist component used by [TrackIdentity].
String canonicalNormalizedArtist(String artist) =>
    normalizeTrackIdentityPart(artist);

/// Default maximum duration difference for metadata-based equivalence.
const Duration trackIdentityDurationTolerance = Duration(seconds: 3);

/// Returns canonical normalized title and artist metadata for [track].
TrackIdentity canonicalTrackIdentity(Track track) =>
    TrackIdentity.fromTrack(track);

/// Whether two tracks refer to the same recording.
///
/// Matching non-empty source video ids are authoritative. Tracks with
/// different or missing ids may still match when complete canonical metadata
/// and both known durations agree within [durationTolerance].
bool tracksEquivalent(
  Track first,
  Track second, {
  Duration durationTolerance = trackIdentityDurationTolerance,
}) {
  if (durationTolerance.isNegative) {
    throw ArgumentError.value(
      durationTolerance,
      'durationTolerance',
      'must not be negative',
    );
  }

  final firstVideoId = first.sourceVideoId.trim();
  final secondVideoId = second.sourceVideoId.trim();
  if (firstVideoId.isNotEmpty && firstVideoId == secondVideoId) {
    return true;
  }

  final firstIdentity = canonicalTrackIdentity(first);
  final secondIdentity = canonicalTrackIdentity(second);
  if (!firstIdentity.isComplete || firstIdentity != secondIdentity) {
    return false;
  }

  final firstDurationMs = first.duration.inMilliseconds;
  final secondDurationMs = second.duration.inMilliseconds;
  if (firstDurationMs <= 0 || secondDurationMs <= 0) return false;
  return (firstDurationMs - secondDurationMs).abs() <=
      durationTolerance.inMilliseconds;
}

final RegExp _titleDecoration = RegExp(r'\(([^()]*)\)|\[([^\[\]]*)\]');
final RegExp _versionDefiningDecoration = RegExp(
  r'\b(?:live|remix|acoustic)\b',
);
final RegExp _presentationDecoration = RegExp(
  r'^(?:official (?:music )?(?:video|audio)|(?:official )?lyrics?(?: video)?|(?:official )?visualizer)$',
);
final RegExp _remasterDecoration = RegExp(
  r'^(?:\d{4} )?remaster(?:ed)?(?: \d{4})?$',
);

final RegExp _identitySeparators = RegExp(
  r'''[\s!"#$%&'()*+,\-./:;<=>?@\[\\\]^_`{|}~\u00a0\u2010-\u2027]+''',
);

const Map<String, String> _accentGroups = {
  'a': 'àáâãäåāăąǎǟǡǻ',
  'c': 'çćĉċč',
  'd': 'ďđ',
  'e': 'èéêëēĕėęě',
  'g': 'ĝğġģǧ',
  'h': 'ĥħ',
  'i': 'ìíîïĩīĭįıǐ',
  'j': 'ĵ',
  'k': 'ķǩ',
  'l': 'ĺļľŀł',
  'n': 'ñńņňŉŋǹ',
  'o': 'òóôõöøōŏőǒǿ',
  'r': 'ŕŗř',
  's': 'śŝşš',
  't': 'ţťŧ',
  'u': 'ùúûüũūŭůűųǔǖǘǚǜ',
  'w': 'ŵẁẃẅ',
  'y': 'ýÿŷỳ',
  'z': 'źżž',
};
