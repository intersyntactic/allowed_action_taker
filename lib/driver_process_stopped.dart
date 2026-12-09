/// Records that one run of a driver unit stopped: the unit's
/// `ExecStopPost=`, which runs as the driver's user and sees the run's own
/// `INVOCATION_ID` and systemd's `SERVICE_RESULT`. A driver ships it as its
/// own `bin/stopped.dart`:
///
///     export 'package:is_driver_unit_take_loop/driver_process_stopped.dart'
///         show main;
///
/// It writes `driver-process-stopped` for `DRIVER_NAME` to
/// `LOGBOOK_WRITE_SOCKET`, the same settings the driver's service has. The
/// logbook accepts it only from a user its `driver:` line gives that
/// driver, which is why it runs as the driver and not as infra.
library;

import 'dart:convert' show utf8;
import 'dart:io';

import 'package:is_airlock_api/is_airlock_api.dart'
    show DriverProcessStopped, ServiceResult, UnitRun;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart' show DriverName, Kind;

import 'is_driver_unit_take_loop.dart' show WritesEntry, waitFor;

/// How a stop hook ended, as its exit status.
enum StopHookExit {
  /// The stop is recorded, now or by an earlier send of the same bytes.
  recorded(0),

  /// The logbook didn't record it, after every retry.
  notRecorded(1),

  /// A setting is missing, empty or malformed, so nothing was sent. A
  /// `SERVICE_RESULT` not in systemd's form is not one: it is recorded as
  /// `unknown`.
  misconfigured(78);

  const StopHookExit(this.code);

  final int code;
}

/// Records this run's stop from [Platform.environment], and exits with its
/// [StopHookExit.code].
Future<void> main() async {
  final outcome = await recordDriverProcessStopped(Platform.environment);
  // `exit` doesn't wait for stderr, which under systemd is a pipe: without
  // this the line saying why is lost when it matters.
  try {
    await stderr.flush();
  } on Exception {
    // The pipe is gone; the exit status still says it.
  }
  exit(outcome.code);
}

/// The waits between sends of the stop, after a send with no answer, a
/// failed one, or a refusal that may heal: seven and a half seconds of
/// waiting. Each of the five sends can also wait for the writer's own answer
/// timeout (ten seconds in is_logbook_client 0.11), so the hook can take
/// 57.5 seconds; the unit's `TimeoutStopSec` must allow that.
const stopRetryWaits = [
  Duration(milliseconds: 500),
  Duration(seconds: 1),
  Duration(seconds: 2),
  Duration(seconds: 4),
];

/// The absolute path of a unix socket: no NUL, and short enough for this
/// platform's `sun_path`.
final class UnixSocketPath {
  const UnixSocketPath._(this.path);

  final String path;

  /// `sun_path` holds 104 bytes on macOS and 108 on Linux, the terminating
  /// NUL included.
  static final _longest = Platform.isMacOS ? 103 : 107;

  /// [path] as a socket path; null unless it is one.
  static UnixSocketPath? parse(String path) =>
      path.startsWith('/') &&
          !path.contains('\u0000') &&
          utf8.encode(path).length <= _longest
      ? UnixSocketPath._(path)
      : null;

  @override
  String toString() => path;
}

/// The logbook's writer on [socket].
WritesEntry writeToLogbookAt(UnixSocketPath socket) =>
    LogbookWriter(socket.path).write;

/// Writes `line` to stderr.
void writeLineToStderr(String line) => stderr.writeln(line);

/// Records the stop that [environment] describes. Every setting is checked
/// before anything is sent; an empty one counts as not set. The stop is the
/// logbook's only word that the run ended, so a send that may yet land is
/// sent again after each of [retryWaits]. It is the same bytes each time, so
/// one that landed unanswered comes back as already recorded.
Future<StopHookExit> recordDriverProcessStopped(
  Map<String, String> environment, {
  WritesEntry Function(UnixSocketPath socket) writerFor = writeToLogbookAt,
  void Function(String line) report = writeLineToStderr,
  Future<void> Function(Duration delay) wait = waitFor,
  List<Duration> retryWaits = stopRetryWaits,
}) async {
  StopHookExit misconfigured(String why) {
    report('driver process stopped: $why');
    return StopHookExit.misconfigured;
  }

  StopHookExit notRecorded(String why) {
    report('driver process stopped: not recorded: $why');
    return StopHookExit.notRecorded;
  }

  String? setting(String name) => switch (environment[name]) {
    null || '' => null,
    final value => value,
  };
  final name = setting('DRIVER_NAME');
  final id = setting('INVOCATION_ID');
  final given = setting('SERVICE_RESULT');
  final path = setting('LOGBOOK_WRITE_SOCKET');
  if (name == null) return misconfigured('DRIVER_NAME is not set');
  if (id == null) return misconfigured('INVOCATION_ID is not set');
  if (given == null) return misconfigured('SERVICE_RESULT is not set');
  if (path == null) return misconfigured('LOGBOOK_WRITE_SOCKET is not set');
  final driver = DriverName.parse(name);
  if (driver == null) return misconfigured('DRIVER_NAME is not a driver name');
  final run = UnitRun.parse(id);
  if (run == null) return misconfigured('INVOCATION_ID is not a run id');
  final socket = UnixSocketPath.parse(path);
  if (socket == null) {
    return misconfigured('LOGBOOK_WRITE_SOCKET is not an absolute socket path');
  }
  // Recorded whatever systemd reports: a refused result would leave the
  // run's work waiting for the next run.
  var result = ServiceResult.parse(given);
  if (result == null) {
    report(
      'driver process stopped: SERVICE_RESULT is not in systemd\'s form; '
      'recording unknown',
    );
    result = ServiceResult.parse('unknown')!;
  }
  final stopped = DriverProcessStopped(
    driver: driver,
    run: run,
    result: result,
  );
  final write = writerFor(socket);
  final body = stopped.toEntryBody();
  for (var attempt = 0; ; attempt++) {
    final String why;
    switch (await write(Kind.driverProcessStopped, body)) {
      case Written() || AlreadyRecorded():
        return StopHookExit.recorded;
      case NotTip(:final tip):
        return notRecorded('the logbook answered not-the-tip (${tip.hex})');
      case WriteRefused(:final refusal) when !refusal.retryLater:
        return notRecorded('refused ${refusal.why}');
      case WriteRefused(:final refusal):
        why = 'refused ${refusal.why}';
      case WriteFailed(why: final failed) || Unanswered(why: final failed):
        why = failed;
    }
    if (attempt == retryWaits.length) return notRecorded(why);
    await wait(retryWaits[attempt]);
  }
}
