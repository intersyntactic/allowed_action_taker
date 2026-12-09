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

/// The longest socket path `sun_path` holds: 103 bytes on macOS, 107 on
/// Linux, where the drivers run.
int longest(bool macOS) => macOS ? 103 : 107;

final settings = {
  'DRIVER_NAME': 'web',
  'INVOCATION_ID': run,
  'SERVICE_RESULT': 'exit-code',
  'LOGBOOK_WRITE_SOCKET': '/run/logbook/w.sock',
};

/// What one call sent, waited and reported.
typedef Sent = ({
  StopHookExit exit,
  List<({String socket, Kind kind, Uint8List body})> writes,
  List<Duration> waits,
  List<String> reports,
});

/// Runs the hook against a logbook that gives [answers] in turn, repeating
/// the last.
Future<Sent> stop(
  Map<String, String> environment, {
  List<WriteResult> answers = const [Unanswered('unused')],
}) async {
  final writes = <({String socket, Kind kind, Uint8List body})>[];
  final waits = <Duration>[];
  final reports = <String>[];
  final exit = await recordDriverProcessStopped(
    environment,
    writerFor: (socket) => (kind, body, {previous}) async {
      writes.add((
        socket: socket.path,
        kind: kind,
        body: Uint8List.fromList(body),
      ));
      return answers[writes.length - 1 < answers.length
          ? writes.length - 1
          : answers.length - 1];
    },
    report: reports.add,
    wait: (delay) async => waits.add(delay),
  );
  return (exit: exit, writes: writes, waits: waits, reports: reports);
}

void main() {
  final written = Written(anEntry);
  final notAUser = WriteResult.refused(
    const RefusedWithoutDetail(RefusalWithoutDetail.notAUserOfTheDriver),
  );

  test('writes the stop for the driver, the run and its result', () async {
    final sent = await stop(settings, answers: [written]);
    expect(sent.exit, StopHookExit.recorded);
    final write = sent.writes.single;
    expect(write.socket, '/run/logbook/w.sock');
    expect(write.kind, Kind.driverProcessStopped);
    final stopped = DriverProcessStopped.fromEntryBody(write.body);
    expect(stopped.driver.name, 'web');
    expect(stopped.run.id, run);
    expect(stopped.result.wire, 'exit-code');
    expect(sent.waits, isEmpty);
    expect(sent.reports, isEmpty);
  });

  test('already recorded is recorded', () async {
    final sent = await stop(settings, answers: [AlreadyRecorded(anEntry)]);
    expect(sent.exit, StopHookExit.recorded);
  });

  test('a result not in systemd\'s form is recorded as unknown', () async {
    final sent = await stop(
      {...settings, 'SERVICE_RESULT': 'Not A Result'},
      answers: [written],
    );
    expect(sent.exit, StopHookExit.recorded);
    final stopped = DriverProcessStopped.fromEntryBody(sent.writes.single.body);
    expect(stopped.result.wire, 'unknown');
    expect(sent.reports.single, contains('recording unknown'));
  });

  test('refused for good: sent once, not recorded, says why', () async {
    final sent = await stop(settings, answers: [notAUser]);
    expect(sent.exit, StopHookExit.notRecorded);
    expect(sent.writes, hasLength(1));
    expect(
      sent.reports.single,
      'driver process stopped: not recorded: refused not-a-user-of-the-driver',
    );
  });

  test('unanswered, then answered: sent again and recorded', () async {
    final sent = await stop(
      settings,
      answers: [const Unanswered('no socket'), AlreadyRecorded(anEntry)],
    );
    expect(sent.exit, StopHookExit.recorded);
    expect(sent.writes, hasLength(2));
    expect(sent.writes[1].body, sent.writes[0].body);
    expect(sent.waits, [stopRetryWaits.first]);
    expect(sent.reports, isEmpty);
  });

  test('a refusal that may heal is sent again', () async {
    final sent = await stop(
      settings,
      answers: [
        WriteResult.refused(
          const RefusedWithoutDetail(RefusalWithoutDetail.notYet),
        ),
        written,
      ],
    );
    expect(sent.exit, StopHookExit.recorded);
    expect(sent.writes, hasLength(2));
  });

  test('never answered: every retry, then not recorded, says why', () async {
    final sent = await stop(settings, answers: [const Unanswered('no socket')]);
    expect(sent.exit, StopHookExit.notRecorded);
    expect(sent.writes, hasLength(stopRetryWaits.length + 1));
    expect(sent.waits, stopRetryWaits);
    expect(
      sent.reports.single,
      'driver process stopped: not recorded: no socket',
    );
  });

  group('misconfigured, sends nothing:', () {
    for (final name in settings.keys) {
      test('$name not set', () async {
        final sent = await stop({...settings}..remove(name));
        expect(sent.exit, StopHookExit.misconfigured);
        expect(sent.writes, isEmpty);
        expect(sent.reports.single, contains('$name is not set'));
      });

      test('$name empty', () async {
        final sent = await stop({...settings, name: ''});
        expect(sent.exit, StopHookExit.misconfigured);
        expect(sent.writes, isEmpty);
        expect(sent.reports.single, contains('$name is not set'));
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

    for (final (why, path) in [
      ('relative', 'run/logbook/w.sock'),
      ('with a NUL', '/run/logbook/w\u0000.sock'),
      ('longer than sun_path holds', '/${'a' * (longest(Platform.isMacOS))}'),
    ]) {
      test('a socket path $why', () async {
        final sent = await stop({...settings, 'LOGBOOK_WRITE_SOCKET': path});
        expect(sent.exit, StopHookExit.misconfigured);
        expect(sent.writes, isEmpty);
        expect(sent.reports.single, contains('not an absolute socket path'));
      });
    }
  });

  test(
    'a socket path as long as this platform\'s sun_path holds is one',
    () async {
      final path = '/${'a' * (longest(Platform.isMacOS) - 1)}';
      final sent = await stop(
        {...settings, 'LOGBOOK_WRITE_SOCKET': path},
        answers: [written],
      );
      expect(sent.exit, StopHookExit.recorded);
      expect(sent.writes.single.socket, path);
    },
  );

  test('bin/stopped runs the exported main: every setting empty exits 78, '
      'and the reason reaches stderr', () async {
    final result = await Process.run(
      Platform.resolvedExecutable,
      ['run', 'bin/stopped.dart'],
      environment: {for (final name in settings.keys) name: ''},
    );
    expect(result.exitCode, 78, reason: '${result.stderr}');
    expect('${result.stderr}', contains('DRIVER_NAME is not set'));
  });
}
