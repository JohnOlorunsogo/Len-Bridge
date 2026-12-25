import 'package:flutter/foundation.dart';

/// How the streamed picture's orientation is chosen.
enum CaptureOrientationLock {
  /// Follow the phone's orientation sensor.
  auto('auto'),

  /// Always stream landscape, whatever the sensor reads.
  landscape('landscape'),

  /// Always stream portrait, whatever the sensor reads.
  portrait('portrait');

  const CaptureOrientationLock(this.wire);

  /// Value sent to `MainActivity.setCaptureOrientation`.
  final String wire;
}

/// The user's orientation choice: a lock plus extra clockwise quarter turns.
@immutable
class CaptureOrientation {
  /// Creates a [CaptureOrientation]; [quarterTurns] wraps into `0..3`.
  const CaptureOrientation({
    this.lock = CaptureOrientationLock.auto,
    int quarterTurns = 0,
  }) : quarterTurns = quarterTurns % 4;

  /// Parses [encode]'s output, falling back to [CaptureOrientation.new] defaults.
  factory CaptureOrientation.decode(String? raw) {
    final parts = (raw ?? '').split(':');
    final lock = CaptureOrientationLock.values.firstWhere(
      (CaptureOrientationLock l) => l.wire == parts.first,
      orElse: () => CaptureOrientationLock.auto,
    );
    final turns = parts.length > 1 ? int.tryParse(parts[1]) ?? 0 : 0;
    return CaptureOrientation(lock: lock, quarterTurns: turns);
  }

  /// Orientation source.
  final CaptureOrientationLock lock;

  /// Extra clockwise rotation in quarter turns (`0..3`).
  final int quarterTurns;

  /// Extra rotation in degrees (`0`, `90`, `180`, `270`).
  int get degrees => quarterTurns * 90;

  /// The same choice rotated a further 90° clockwise.
  CaptureOrientation rotatedClockwise() =>
      CaptureOrientation(lock: lock, quarterTurns: quarterTurns + 1);

  /// The same rotation with a different [lock].
  CaptureOrientation withLock(CaptureOrientationLock next) =>
      CaptureOrientation(lock: next, quarterTurns: quarterTurns);

  /// Compact form for storage, e.g. `landscape:1`.
  String encode() => '${lock.wire}:$quarterTurns';

  @override
  bool operator ==(Object other) =>
      other is CaptureOrientation &&
      other.lock == lock &&
      other.quarterTurns == quarterTurns;

  @override
  int get hashCode => Object.hash(lock, quarterTurns);

  @override
  String toString() => 'CaptureOrientation(${encode()})';
}
