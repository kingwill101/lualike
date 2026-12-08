// Exclusive wall time for the CLI entry chunk and its suite-file dofile.
// Loads initiated by the Lua test itself stay in the execution stage.
final class BytecodePhaseTiming {
  static BytecodePhaseTiming? current;

  final String? suiteFile;
  final totals = <String, int>{};
  final _clock = Stopwatch();
  String? _phase;
  bool _claimedFile = false;
  bool preparingFile = false;

  BytecodePhaseTiming(this.suiteFile);

  bool claimFile(String filename) {
    if (_claimedFile || filename != suiteFile) return false;
    _claimedFile = true;
    preparingFile = true;
    return true;
  }

  void record(String phase, Duration duration) {
    totals.update(
      phase,
      (n) => n + duration.inMicroseconds,
      ifAbsent: () => duration.inMicroseconds,
    );
  }

  void switchTo(String? phase) {
    final previous = _phase;
    if (previous != null) record(previous, _clock.elapsed);
    _phase = phase;
    _clock.reset();
    if (phase == null) {
      _clock.stop();
    } else {
      _clock.start();
    }
  }
}
