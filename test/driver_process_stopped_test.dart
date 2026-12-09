import 'dart:io';
import 'dart:typed_data';

import 'package:is_airlock_api/is_airlock_api.dart' show DriverProcessStopped;
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_driver_unit_take_loop/driver_process_stopped.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart'
    show Kind, RefusalWithoutDetail, RefusedWithoutDetail;
import 'package:test/test.dart';

final anEntry = ObjectId.of(Uint8List.fromList([1]));

const run = '0123456789abcdef0123456789abcdef';

final settings = {
  'DRIVER_NAME': 'web',
  'INVOCATION_ID': run,
  'SERVICE_RESULT': 'exit-code',
  'LOGBOOK_WRITE_SOCKET': '/run/logbook/w.sock',
};

/// What one call sent, and what it reported.
typedef Sent = ({
  StopHookExit exit,
  List<({String socket, Kind kind, Uint8List body})> writes,
  List<String> reports,
});

Future<Sent> stop(
  Map<String, String> environment, {
  WriteResult answer = const Unanswered('unused'),
}) async {
  final writes = <({String socket, Kind kind, Uint8List body})>[];
  final reports = <String>[];
  final exit = await recordDriverProcessStopped(
    environment,
    writerFor: (socket) => (kind, body, {previous}) async {
      writes.add((socket: socket, kind: kind, body: Uint8List.fromList(body)));
      return answer;
    },
    report: reports.add,
  );
  return (exit: exit, writes: writes, reports: reports);
}

void main() {
  final written = Written(anEntry);

  test('writes the stop for the driver, the run and its result', () async {
    final sent = await stop(settings, answer: written);
    expect(sent.exit, StopHookExit.recorded);
    final write = sent.writes.single;
    expect(write.socket, '/run/logbook/w.sock');
    expect(write.kind, Kind.driverProcessStopped);
    final stopped = DriverProcessStopped.fromEntryBody(write.body);
    expect(stopped.driver.name, 'web');
    expect(stopped.run.id, run);
    expect(stopped.result.wire, 'exit-code');
    expect(sent.reports, isEmpty);
  });

  test('already recorded is recorded', () async {
    final sent = await stop(settings, answer: AlreadyRecorded(anEntry));
    expect(sent.exit, StopHookExit.recorded);
  });

  test('a result not in systemd\'s form is recorded as unknown', () async {
    final sent = await stop({
      ...settings,
      'SERVICE_RESULT': 'Not A Result',
    }, answer: written);
    expect(sent.exit, StopHookExit.recorded);
    final stopped = DriverProcessStopped.fromEntryBody(sent.writes.single.body);
    expect(stopped.result.wire, 'unknown');
    expect(sent.reports.single, contains('recording unknown'));
  });

  test('refused or unanswered: not recorded', () async {
    for (final answer in [
      WriteResult.refused(
        const RefusedWithoutDetail(RefusalWithoutDetail.notAUserOfTheDriver),
      ),
      const Unanswered('no socket'),
    ]) {
      final sent = await stop(settings, answer: answer);
      expect(sent.exit, StopHookExit.notRecorded);
      expect(
        sent.reports.single,
        anyOf(
          contains('not recorded: refused not-a-user-of-the-driver'),
          contains('not recorded: no socket'),
        ),
      );
    }
  });

  group('misconfigured, sends nothing:', () {
    for (final name in settings.keys) {
      test('$name not set', () async {
        final sent = await stop({...settings}..remove(name));
        expect(sent.exit, StopHookExit.misconfigured);
        expect(sent.writes, isEmpty);
        expect(sent.reports.single, contains(name));
      });
    }

    test('a driver name that is not one', () async {
      final sent = await stop({...settings, 'DRIVER_NAME': 'web driver'});
      expect(sent.exit, StopHookExit.misconfigured);
      expect(sent.writes, isEmpty);
    });

    test('a run id that is not one', () async {
      final sent = await stop({...settings, 'INVOCATION_ID': 'not-a-run'});
      expect(sent.exit, StopHookExit.misconfigured);
      expect(sent.writes, isEmpty);
    });
  });

  test(
    'bin/stopped runs the exported main: exits 78 with no settings',
    () async {
      final result = await Process.run(
        Platform.resolvedExecutable,
        ['run', 'bin/stopped.dart'],
        environment: {for (final name in settings.keys) name: ''},
      );
      expect(result.exitCode, 78, reason: '${result.stderr}');
    },
  );
}
