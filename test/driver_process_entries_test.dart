import 'dart:convert';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart';
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show Suit;
import 'package:is_program_request_vocabulary/is_program_request_vocabulary.dart';
import 'package:test/test.dart';

final webDriver = DriverName.parse('web-driver')!;
final suit3 = Suit.parse('suit-3')!;
final run = UnitRun.parse('0123456789abcdef0123456789abcdef')!;
final folder = ProgramsFolder.parse('/opt/programs')!;

JsonObject throughText(JsonObject json) => JsonObject.decode(jsonEncode(json));

Matcher refusedAt(String part) => throwsA(
  isA<FormatException>().having((e) => e.message, 'message', startsWith(part)),
);

void main() {
  test("an untaken allow ends as NothingRan, its why the loop's text", () {
    expect(
      [for (final why in WhyAnUntakenAllowEnded.values) why.outcome.why],
      ['closed', 'expired'],
    );
    expect(WhyAnUntakenAllowEnded.expired.outcome, isA<NothingRan>());
  });

  test('a unit run is 32 lowercase hexadecimal digits, read from '
      'INVOCATION_ID', () {
    expect(UnitRun.parse('0123456789ABCDEF0123456789abcdef'), isNull);
    expect(UnitRun.parse('0123456789abcdef'), isNull);
    expect(UnitRun.parse(run.id), run);
    expect(UnitRun.fromEnvironment({'INVOCATION_ID': run.id}), run);
    expect(UnitRun.fromEnvironment({}), isNull);
    expect(UnitRun.fromEnvironment({'INVOCATION_ID': 'not one'}), isNull);
  });

  test("a suit's program and file drivers are named once, and the program "
      'driver reads back to its suit', () {
    expect(programDriverOf(suit3).name, 'program-driver-suit-3');
    expect(fileDriverOf(suit3).name, 'file-driver-suit-3');
    expect(suitOfProgramDriver(programDriverOf(suit3))?.name, 'suit-3');
    expect(suitOfProgramDriver(webDriver), isNull);
    expect(suitOfProgramDriver(fileDriverOf(suit3)), isNull);
  });

  test('serving reads back as written, the driver only from its line', () {
    final plain = DriverProcessServing.fromJson(
      webDriver,
      throughText(OtherDriverProcessServing.of(webDriver, run)!.toJson()),
    );
    expect(plain, isA<OtherDriverProcessServing>());
    expect((plain.driver, plain.run), (webDriver, run));

    final git = ProgramName.parse('git')!;
    final program = DriverProcessServing.fromJson(
      programDriverOf(suit3),
      throughText(
        ProgramDriverProcessServing(
          suit: suit3,
          run: run,
          programsFolder: folder,
          installedPrograms: {git},
        ).toJson(),
      ),
    );
    final served =
        program as ProgramDriverProcessServing; // cast-ok: written as one
    expect(served.suit.name, 'suit-3');
    expect(served.installedPrograms, [git]);
    expect(served.programsFolder, folder);
    expect(program.driver, programDriverOf(suit3));
    expect(
      ProgramDriverProcessServing(
        suit: suit3,
        run: run,
        programsFolder: folder,
        installedPrograms: {git},
      ).toJson().containsKey('suit'),
      isFalse,
    );
  });

  test("a suit's program driver serves only with its installed programs, "
      'chosen by the driver line alone', () {
    expect(OtherDriverProcessServing.of(programDriverOf(suit3), run), isNull);
    expect(
      () => DriverProcessServing.fromJson(
        programDriverOf(suit3),
        JsonObject.of({'run': run.id}),
      ),
      refusedAt('serving'),
    );
    final none = DriverProcessServing.fromJson(
      programDriverOf(suit3),
      JsonObject.of({
        'run': run.id,
        'installedPrograms': <String>[],
        'programsFolder': '/opt/programs',
      }),
    );
    expect(
      (none as ProgramDriverProcessServing).installedPrograms,
      isEmpty,
    ); // cast-ok: a program driver
  });

  test("a suit's program driver serves only with the absolute folder its "
      'programs are read from, written as a string', () {
    final json = ProgramDriverProcessServing(
      suit: suit3,
      run: run,
      programsFolder: folder,
      installedPrograms: const [],
    ).toJson();
    expect(json['programsFolder'], '/opt/programs');
    JsonObject without(String key) => JsonObject.of({
      for (final k in json.keys)
        if (k != key) k: json[k],
    });
    expect(
      () => DriverProcessServing.fromJson(
        programDriverOf(suit3),
        without('programsFolder'),
      ),
      refusedAt('serving.programsFolder'),
    );
    for (final bad in <Object?>[
      'opt/programs',
      '/opt/programs/',
      '/opt/../etc',
      '/',
      1,
      null,
    ]) {
      expect(
        () => DriverProcessServing.fromJson(
          programDriverOf(suit3),
          JsonObject.of({...without('programsFolder'), 'programsFolder': bad}),
        ),
        refusedAt('serving.programsFolder'),
        reason: '$bad',
      );
    }
    expect(
      () => DriverProcessServing.fromJson(
        webDriver,
        JsonObject.of({'run': run.id, 'programsFolder': '/opt/programs'}),
      ),
      refusedAt('serving'),
    );
  });

  test('installed programs are kept once each, sorted and frozen', () {
    final [git, dart, ls] = [
      for (final n in ['git', 'dart', 'ls']) ProgramName.parse(n)!,
    ];
    final given = {git, dart};
    final serving = ProgramDriverProcessServing(
      suit: suit3,
      run: run,
      programsFolder: folder,
      installedPrograms: [...given, git],
    );
    given.add(ls);
    expect(
      [for (final p in serving.installedPrograms) p.value],
      ['dart', 'git'],
    );
    expect(() => serving.installedPrograms.add(ls), throwsUnsupportedError);
    expect(serving.toJson()['installedPrograms'], ['dart', 'git']);
  });

  test("serving and stopped are written as the logbook's driver line, "
      'then one line of JSON, and read back the same way', () {
    final git = ProgramName.parse('git')!;
    final serving = ProgramDriverProcessServing(
      suit: suit3,
      run: run,
      programsFolder: folder,
      installedPrograms: {git},
    );
    final body = serving.toEntryBody();
    expect(
      utf8.decode(body),
      'driver program-driver-suit-3\n'
      '{"installedPrograms":["git"],"programsFolder":"/opt/programs",'
      '"run":"${run.id}"}\n',
    );
    final back = DriverProcessServing.fromEntryBody(
      body,
    ) as ProgramDriverProcessServing; // cast-ok: written as one
    expect((back.suit.name, back.run), ('suit-3', run));

    final stopped = DriverProcessStopped(
      driver: webDriver,
      run: run,
      result: ServiceResult.parse('success')!,
    );
    final stoppedBack = DriverProcessStopped.fromEntryBody(
      stopped.toEntryBody(),
    );
    expect((stoppedBack.driver, stoppedBack.run), (webDriver, run));
    expect(DriverProcessServing.kind, 'driver-process-serving');
    expect(DriverProcessStopped.kind, 'driver-process-stopped');

    for (final (why, bad) in [
      ('no driver line', '{"run":"${run.id}"}\n'),
      ('two lines', 'driver web-driver\n{"run":"${run.id}"}\n{}\n'),
      ('no newline', 'driver web-driver\n{"run":"${run.id}"}'),
      (
        'programs under a driver no suit has',
        'driver web-driver\n{"run":"${run.id}","installedPrograms":[]}\n',
      ),
    ]) {
      expect(
        () => DriverProcessServing.fromEntryBody(
          Uint8List.fromList(utf8.encode(bad)),
        ),
        throwsFormatException,
        reason: why,
      );
    }
  });

  test('a body whose JSON line is not JSON is refused, naming the entry', () {
    expect(
      () => DriverProcessServing.fromEntryBody(
        Uint8List.fromList(utf8.encode('driver web-driver\n{not json\n')),
      ),
      refusedAt('serving: not a JSON object'),
    );
  });

  test('serving is read strictly, naming the part', () {
    expect(
      () => DriverProcessServing.fromJson(
        webDriver,
        JsonObject.of({'run': run.id, 'driver': 'web-driver'}),
      ),
      refusedAt('serving'),
    );
    expect(
      () =>
          DriverProcessServing.fromJson(webDriver, JsonObject.of({'run': 'x'})),
      refusedAt('serving.run'),
    );
    expect(
      () => DriverProcessServing.fromJson(
        webDriver,
        JsonObject.of({
          'run': run.id,
          'installedPrograms': ['git'],
        }),
      ),
      refusedAt('serving: carries a key not expected here'),
    );
  });

  test("stopped reads back as written, and a result systemd adds later "
      'still reads', () {
    final stopped = DriverProcessStopped.fromJson(
      webDriver,
      throughText(
        DriverProcessStopped(
          driver: webDriver,
          run: run,
          result: ServiceResult.parse('exit-code')!,
        ).toJson(),
      ),
    );
    expect((stopped.driver, stopped.run), (webDriver, run));
    expect(
      stopped.result,
      const KnownServiceResult(SystemdServiceResult.exitCode),
    );
    expect(
      ServiceResult.parse('exec-condition'),
      isA<UnrecognisedServiceResult>(),
    );
    expect(ServiceResult.parse('exec-condition')!.wire, 'exec-condition');
    expect(ServiceResult.parse('Exit Code'), isNull);
    expect(
      () => DriverProcessStopped.fromJson(
        webDriver,
        JsonObject.of({'run': run.id, 'result': 'Exit Code'}),
      ),
      refusedAt('stopped.result'),
    );
  });
}
