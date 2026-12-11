import 'dart:convert' show utf8;
import 'dart:io';

import 'package:is_airlock_api/is_airlock_api.dart'
    show DriverProcessStopped, ServiceResult, UnitRun;
import 'package:is_driver_unit_take_loop/driver_process_stopped.dart';
import 'package:is_logbook/is_logbook.dart';
import 'package:is_logbook/service.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart' show DriverName, Kind;
import 'package:test/test.dart';

const run = '0123456789abcdef0123456789abcdef';

/// The stop hook against a real logbook service, whose sender table gives
/// this user to the driver `web` on a `driver:` line.
void main() {
  final me = Process.runSync('id', ['-un']).stdout.toString().trim();
  late Directory dir;
  late LogbookService service;
  late LogbookWriter writer;
  late LogbookReader reader;
  late Map<String, String> settings;

  setUp(() async {
    // Unix socket paths are short (about 104 bytes on macOS).
    dir = Directory('/tmp').createTempSync('st');
    service = await LogbookService.start(
      Logbook.open(Directory('${dir.path}/j')..createSync())!,
      SenderTable.parse(
        utf8.encode(
          '$me driver-process-stopped\n'
          'reads: $me *\n'
          'driver: web $me=web-driver.service\n',
        ),
      ),
      File('${dir.path}/w.sock'),
      readSocket: File('${dir.path}/r.sock'),
    );
    writer = LogbookWriter('${dir.path}/w.sock');
    reader = LogbookReader('${dir.path}/r.sock');
    settings = {
      'DRIVER_NAME': 'web',
      'INVOCATION_ID': run,
      'SERVICE_RESULT': 'exit-code',
      'LOGBOOK_WRITE_SOCKET': '${dir.path}/w.sock',
    };
  });

  tearDown(() async {
    await service.close();
    dir.deleteSync(recursive: true);
  });

  /// Runs the hook with its own writer; [reports] and [waits] gather what it
  /// said and how often it waited to send again.
  Future<StopHookExit> stop(
    Map<String, String> environment,
    List<String> reports, [
    List<Duration>? waits,
  ]) => recordDriverProcessStopped(
    environment,
    report: reports.add,
    wait: (delay) async => waits?.add(delay),
  );

  test('from a user of the driver: recorded as a root '
      'driver-process-stopped, and recorded once when sent again', () async {
    final reports = <String>[];
    expect(await stop(settings, reports), StopHookExit.recorded);
    expect(await stop(settings, reports), StopHookExit.recorded);
    expect(reports, isEmpty);

    // The bytes the hook sends, sent again, name the entry it made.
    final stopped = DriverProcessStopped(
      driver: DriverName.parse('web')!,
      run: UnitRun.parse(run)!,
      result: ServiceResult.parse('exit-code')!,
    );
    final entry = switch (await writer.write(
      Kind.driverProcessStopped,
      stopped.toEntryBody(),
    )) {
      AlreadyRecorded(:final entry) => entry,
      final other => fail('the hook\'s stop is not in the logbook: $other'),
    };
    final got = switch (await reader.get(entry)) {
      GotEntry(:final entry) => entry,
      final other => fail('$other'),
    };
    expect(got.kind, Kind.driverProcessStopped);
    expect(got.previous, isNull);
    final read = DriverProcessStopped.fromEntryBody(got.body);
    expect(read.driver.name, 'web');
    expect(read.run.id, run);
    expect(read.result.wire, 'exit-code');
  });

  test('for a driver its user does not serve: refused for good, '
      'sent once, not recorded', () async {
    final reports = <String>[];
    final waits = <Duration>[];
    expect(
      await stop({...settings, 'DRIVER_NAME': 'file'}, reports, waits),
      StopHookExit.notRecorded,
    );
    expect(waits, isEmpty);
    expect(
      reports.single,
      'driver process stopped: not recorded: refused not-a-user-of-the-driver',
    );
  });
}
