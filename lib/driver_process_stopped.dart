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

import 'dart:io';

import 'package:is_airlock_api/is_airlock_api.dart'
    show DriverProcessStopped, ServiceResult, UnitRun;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart' show DriverName, Kind;

import 'is_driver_unit_take_loop.dart' show WritesEntry;

/// How a stop hook ended, as its exit status.
enum StopHookExit {
  /// The stop is recorded, now or by an earlier send of the same bytes.
  recorded(0),

  /// The logbook didn't record it.
  notRecorded(1),

  /// A setting is missing or malformed, so nothing was sent.
  misconfigured(78);

  const StopHookExit(this.code);

  final int code;
}

/// Records this run's stop from [Platform.environment], and exits with its
/// [StopHookExit.code].
Future<void> main() async =>
    exit((await recordDriverProcessStopped(Platform.environment)).code);

/// The logbook's writer on [socket].
WritesEntry writeToLogbookAt(String socket) => LogbookWriter(socket).write;

/// Writes `line` to stderr.
void writeLineToStderr(String line) => stderr.writeln(line);

/// Records the stop that [environment] describes. Every setting is checked
/// before anything is sent.
Future<StopHookExit> recordDriverProcessStopped(
  Map<String, String> environment, {
  WritesEntry Function(String socket) writerFor = writeToLogbookAt,
  void Function(String line) report = writeLineToStderr,
}) async {
  StopHookExit misconfigured(String why) {
    report('driver process stopped: $why');
    return StopHookExit.misconfigured;
  }

  StopHookExit notRecorded(String why) {
    report('driver process stopped: not recorded: $why');
    return StopHookExit.notRecorded;
  }

  final name = environment['DRIVER_NAME'];
  final id = environment['INVOCATION_ID'];
  final given = environment['SERVICE_RESULT'];
  final socket = environment['LOGBOOK_WRITE_SOCKET'];
  if (name == null) return misconfigured('DRIVER_NAME is not set');
  if (id == null) return misconfigured('INVOCATION_ID is not set');
  if (given == null) return misconfigured('SERVICE_RESULT is not set');
  if (socket == null) return misconfigured('LOGBOOK_WRITE_SOCKET is not set');
  final driver = DriverName.parse(name);
  if (driver == null) return misconfigured('DRIVER_NAME is not a driver name');
  final run = UnitRun.parse(id);
  if (run == null) return misconfigured('INVOCATION_ID is not a run id');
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
  switch (await writerFor(socket)(
    Kind.driverProcessStopped,
    stopped.toEntryBody(),
  )) {
    case Written() || AlreadyRecorded():
      return StopHookExit.recorded;
    case NotTip(:final tip):
      return notRecorded('the logbook answered not-the-tip (${tip.hex})');
    case WriteRefused(:final refusal):
      return notRecorded('refused ${refusal.why}');
    case WriteFailed(:final why) || Unanswered(:final why):
      return notRecorded(why);
  }
}
