import 'dart:convert' show jsonEncode, utf8;
import 'dart:typed_data' show Uint8List;

import 'package:checked_json/checked_json.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show DriverHeadedBody, DriverName, Kind;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart'
    show NothingRan;
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show FileDriverUser, ProgramDriverUser, Suit;
import 'package:is_program_request_vocabulary/is_program_request_vocabulary.dart'
    show ProgramName, ProgramsFolder;

/// Why an allow no driver took ended without running: the only two ways
/// the flight director may end one, by writing [outcome] as the first entry
/// after it. The logbook accepts that entry only when the trajectory is
/// closed or its clock is past the allow's valid-until, and never reads
/// [why].
enum WhyAnUntakenAllowEnded {
  /// The trajectory closed before any driver took it.
  closed('closed'),

  /// No driver took it before its valid-until.
  expired('expired');

  const WhyAnUntakenAllowEnded(this.why);

  /// The text of [outcome]'s `why`, which the loop reads as text.
  final String why;

  /// The outcome the flight director writes after the allow.
  NothingRan get outcome => NothingRan(why);
}

/// One run of a driver unit, as systemd names it: `$INVOCATION_ID`, 32
/// lowercase hexadecimal digits. The unit's stop hook names the same run,
/// so it can end exactly the run that started.
final class UnitRun {
  const UnitRun._(this.id);

  final String id;

  static final _hex32 = RegExp(r'^[0-9a-f]{32}$');

  /// [id] as a run; null unless it is 32 lowercase hexadecimal digits.
  static UnitRun? parse(String id) =>
      _hex32.hasMatch(id) ? UnitRun._(id) : null;

  /// This process's run, read from [environment]'s `INVOCATION_ID`, which
  /// the caller passes, such as `Platform.environment`; null when it is
  /// absent or malformed, as when not started by systemd. A driver that
  /// gets null doesn't start.
  static UnitRun? fromEnvironment(Map<String, String> environment) =>
      switch (environment['INVOCATION_ID']) {
        final id? => parse(id),
        null => null,
      };

  @override
  bool operator ==(Object other) => other is UnitRun && other.id == id;

  @override
  int get hashCode => id.hashCode;
}

/// How a driver unit's run ended, as systemd's `$SERVICE_RESULT` says it:
/// one systemd documents, or one it added after this list, kept as given,
/// so a stopped entry always reads and always ends its run.
sealed class ServiceResult {
  const ServiceResult();

  /// As systemd writes it.
  String get wire;

  static final _words = RegExp(r'^[a-z]+(-[a-z]+)*$');

  /// [wire] as a result: a [KnownServiceResult] when systemd documents it,
  /// an [UnrecognisedServiceResult] for any other lowercase words joined
  /// by hyphens, and null for anything else.
  static ServiceResult? parse(String wire) => switch (SystemdServiceResult
      .values
      .where((r) => r.wire == wire)
      .firstOrNull) {
    final known? => KnownServiceResult(known),
    null when _words.hasMatch(wire) => UnrecognisedServiceResult._(wire),
    null => null,
  };
}

/// The results systemd documents for `$SERVICE_RESULT`.
enum SystemdServiceResult {
  success('success'),
  protocol('protocol'),
  timeout('timeout'),
  exitCode('exit-code'),
  signal('signal'),
  coreDump('core-dump'),
  watchdog('watchdog'),
  startLimitHit('start-limit-hit'),
  resources('resources'),
  oomKill('oom-kill');

  const SystemdServiceResult(this.wire);

  final String wire;
}

/// A result systemd documents.
final class KnownServiceResult extends ServiceResult {
  const KnownServiceResult(this.result);

  final SystemdServiceResult result;

  @override
  String get wire => result.wire;

  @override
  bool operator ==(Object other) =>
      other is KnownServiceResult && other.result == result;

  @override
  int get hashCode => result.hashCode;
}

/// A result this list doesn't know, kept as systemd wrote it.
final class UnrecognisedServiceResult extends ServiceResult {
  const UnrecognisedServiceResult._(this.wire);

  @override
  final String wire;

  @override
  bool operator ==(Object other) =>
      other is UnrecognisedServiceResult && other.wire == wire;

  @override
  int get hashCode => wire.hashCode;
}

/// A driver an allow is addressed to, by what it serves, so an
/// allow's case fixes which kind of driver takes it. A driver's name is the OS
/// user of the driver unit that serves it.
sealed class Driver {
  const Driver();

  /// This driver's name, as an allow's driver line writes it.
  DriverName get name;

  @override
  bool operator ==(Object other) => other is Driver && other.name == name;

  @override
  int get hashCode => name.hashCode;

  @override
  String toString() => name.name;
}

/// The driver that serves one suit's files, reads and writes, as its OS
/// [user].
final class FileDriver extends Driver {
  const FileDriver(this.user);

  /// [name] as a file driver; null unless it is one.
  static FileDriver? named(DriverName name) =>
      switch (FileDriverUser.parse(name.name)) {
        final user? => FileDriver(user),
        null => null,
      };

  final FileDriverUser user;

  /// The suit whose files it serves.
  Suit get suit => user.suit;

  @override
  DriverName get name => _driverNamed(user.name);
}

/// The driver that serves one suit's programs, starts, as its OS [user].
/// The flight director addresses a program action from the proposal's
/// suit through this, never from an entry a driver wrote.
final class ProgramDriver extends Driver {
  const ProgramDriver(this.user);

  /// [name] as a program driver; null unless it is one.
  static ProgramDriver? named(DriverName name) =>
      switch (ProgramDriverUser.parse(name.name)) {
        final user? => ProgramDriver(user),
        null => null,
      };

  final ProgramDriverUser user;

  /// The suit whose programs it starts.
  Suit get suit => user.suit;

  @override
  DriverName get name => _driverNamed(user.name);
}

/// A driver user's [name] as the driver's name, which is the same text.
DriverName _driverNamed(String name) =>
    DriverName.parse(name)!; // a driver user's name is a driver name's letters

/// The one driver that serves web requests and fetches, for every suit: one
/// driver sends both, since a fetch is a GET that keeps its body.
final class WebDriver extends Driver {
  const WebDriver._();

  static const web = WebDriver._();

  /// [name] as the web driver; null unless it is its name.
  static WebDriver? named(DriverName name) => name == web.name ? web : null;

  @override
  DriverName get name => DriverName.parse('web-driver')!; // a name's letters
}

/// The model driver a model call's sign-in maps to, shared
/// across suits. Which sign-in maps to which driver is deployment data,
/// handed to the flight director when it decides, so its name is not fixed
/// here.
final class ModelDriver extends Driver {
  const ModelDriver._(this.name);

  /// [name] as a model driver; null when it names a file, program or
  /// web driver, which no model call is addressed to.
  static ModelDriver? named(DriverName name) =>
      FileDriver.named(name) == null &&
          ProgramDriver.named(name) == null &&
          WebDriver.named(name) == null
      ? ModelDriver._(name)
      : null;

  @override
  final DriverName name;
}

/// A driver process, one run of a driver unit, started serving: written by
/// the process once its own start checks pass, then it subscribes. Its
/// driver is serving from this entry until a [DriverProcessStopped] with
/// the same [run], and a serving entry with a new run ends any earlier
/// process of that driver left without one, as after a power loss. The
/// flight director denies at once an action whose driver has no process
/// serving.
sealed class DriverProcessServing {
  const DriverProcessServing();

  /// The kind of its logbook entry, as is_logbook_vocabulary names it.
  static String get kind => Kind.driverProcessServing.name;

  /// This serving as its logbook entry's body: is_logbook_vocabulary's
  /// driver line, the only place the driver is written, then one line of
  /// [toJson].
  Uint8List toEntryBody() => _driverHeadedBody(driver, toJson());

  /// [body] read back as [toEntryBody] wrote it; throws a
  /// [FormatException] naming the part when it has no driver line, isn't
  /// exactly one line of JSON after it, or [fromJson] refuses that JSON.
  static DriverProcessServing fromEntryBody(
    Uint8List body, [
    String field = 'serving',
  ]) {
    final (driver, json) = _readDriverHeadedBody(body, field);
    return fromJson(driver, json, field);
  }

  /// The driver this process serves.
  DriverName get driver;

  /// This process's run of its driver unit.
  UnitRun get run;

  /// The JSON after the entry's driver line, which is is_logbook_vocabulary's
  /// and the only place the driver is written.
  JsonObject toJson();

  /// [json], the JSON after an entry's driver line naming [driver], read
  /// back strictly, its case chosen by [driver] alone: a
  /// [ProgramDriverProcessServing], which must list its installed programs
  /// (an empty list is the honest "none") and the folder it reads them from,
  /// when [driver] is a suit's program driver, and
  /// [OtherDriverProcessServing] otherwise. A key the case does not know, or
  /// a part that is not what it names, throws a [FormatException] naming the
  /// part.
  static DriverProcessServing fromJson(
    DriverName driver,
    JsonObject json, [
    String field = 'serving',
  ]) => _at(field, () {
    final run = _runFromJson(json, field);
    final user = ProgramDriver.named(driver)?.user;
    if (user == null) {
      _exactly(field, json, const {'run', 'streamsModelText'});
      final streamsModelText = json.has('streamsModelText');
      if (streamsModelText && !json.boolean('streamsModelText')) {
        throw FormatException(
          '$field.streamsModelText: not true, the only value it is written as',
        );
      }
      return OtherDriverProcessServing._(
        driver,
        run,
        streamsModelText: streamsModelText,
      );
    }
    _exactly(field, json, const {'run', 'installedPrograms', 'programsFolder'});
    return ProgramDriverProcessServing(
      user: user,
      run: run,
      programsFolder: ProgramsFolder.fromJson(json.value('programsFolder')),
      installedPrograms: [
        for (final (i, name) in json.strings('installedPrograms').indexed)
          ProgramName.parse(name) ??
              (throw FormatException(
                '$field.installedPrograms[$i]: not a program',
              )),
      ],
    );
  });
}

/// A process of any driver but a suit's program driver: its [driver], as
/// the unit's configuration names it once for both the process and its
/// stop hook.
final class OtherDriverProcessServing extends DriverProcessServing {
  const OtherDriverProcessServing._(
    this.driver,
    this.run, {
    required this.streamsModelText,
  });

  /// [run] serving [driver]; null when [driver] is a suit's program driver, which
  /// only a [ProgramDriverProcessServing], with its installed programs, may serve.
  static OtherDriverProcessServing? of(
    DriverName driver,
    UnitRun run, {
    bool streamsModelText = false,
  }) => ProgramDriver.named(driver) == null
      ? OtherDriverProcessServing._(
          driver,
          run,
          streamsModelText: streamsModelText,
        )
      : null;

  @override
  final DriverName driver;

  @override
  final UnitRun run;

  /// Whether this process can write a model call's text in pieces while the
  /// call is still answering. The driver's own claim, which means something
  /// only from a model driver. The flight director reads it when it decides,
  /// before any process takes the call, so it grants nothing by itself: a
  /// process streams only when the allow it took carries a stream grant.
  /// Written only when true.
  final bool streamsModelText;

  @override
  JsonObject toJson() => JsonObject.of({
    'run': run.id,
    if (streamsModelText) 'streamsModelText': true,
  });
}

/// A process of a suit's program driver, running as [user], the programs its runner has
/// installed, which trajectory_runner checks a trajectory's programs against
/// before it starts, and the folder it reads them from, in which the flight
/// director names the file each allowed run starts. Its driver is named
/// for [user], written once, in the entry's driver line, which the logbook
/// accepts only from a user of that driver, so no driver can serve as
/// another suit's.
final class ProgramDriverProcessServing extends DriverProcessServing {
  /// [installedPrograms] kept once each, sorted by name, and frozen, so one
  /// set of programs is always written as the same bytes.
  ProgramDriverProcessServing({
    required this.user,
    required this.run,
    required this.programsFolder,
    required Iterable<ProgramName> installedPrograms,
  }) : installedPrograms = _onceEachByName(installedPrograms);

  static List<ProgramName> _onceEachByName(Iterable<ProgramName> programs) {
    final byName = {for (final p in programs) p.value: p};
    return List.unmodifiable([
      for (final name in byName.keys.toList()..sort()) byName[name]!,
    ]);
  }

  final ProgramDriverUser user;

  /// The suit whose programs it starts.
  Suit get suit => user.suit;

  @override
  final UnitRun run;

  /// Each installed program once, sorted by name.
  final List<ProgramName> installedPrograms;

  /// The folder [installedPrograms] were read from.
  final ProgramsFolder programsFolder;

  @override
  DriverName get driver => ProgramDriver(user).name;

  @override
  JsonObject toJson() => JsonObject.of({
    'run': run.id,
    'installedPrograms': [for (final p in installedPrograms) p.value],
    'programsFolder': programsFolder.toJson(),
  });
}

/// A process of [driver] stopped: written by the unit's stop hook, which
/// runs as the unit's user, naming the [run] it ends and how it ended. It
/// ends only its own run, so one that arrives late cannot end the run
/// after it, and one for a run the flight director never saw serving, as
/// when the process exits before its start checks pass, ends nothing.
final class DriverProcessStopped {
  const DriverProcessStopped({
    required this.driver,
    required this.run,
    required this.result,
  });

  /// The kind of its logbook entry, as is_logbook_vocabulary names it.
  static String get kind => Kind.driverProcessStopped.name;

  /// This stop as its logbook entry's body, as
  /// [DriverProcessServing.toEntryBody] writes one.
  Uint8List toEntryBody() => _driverHeadedBody(driver, toJson());

  /// [body] read back as [toEntryBody] wrote it, as
  /// [DriverProcessServing.fromEntryBody] reads one.
  static DriverProcessStopped fromEntryBody(
    Uint8List body, [
    String field = 'stopped',
  ]) {
    final (driver, json) = _readDriverHeadedBody(body, field);
    return fromJson(driver, json, field);
  }

  final DriverName driver;
  final UnitRun run;
  final ServiceResult result;

  /// The JSON after the entry's driver line.
  JsonObject toJson() => JsonObject.of({'run': run.id, 'result': result.wire});

  /// [json], the JSON after an entry's driver line naming [driver], read back
  /// strictly, as [DriverProcessServing.fromJson] reads.
  static DriverProcessStopped fromJson(
    DriverName driver,
    JsonObject json, [
    String field = 'stopped',
  ]) => _at(field, () {
    _exactly(field, json, const {'run', 'result'});
    return DriverProcessStopped(
      driver: driver,
      run: _runFromJson(json, field),
      result:
          ServiceResult.parse(json.string('result')) ??
          (throw FormatException(
            '$field.result: not lowercase words joined by hyphens',
          )),
    );
  });
}

/// [json] after [driver]'s line, written by is_logbook_vocabulary.
Uint8List _driverHeadedBody(DriverName driver, JsonObject json) =>
    DriverHeadedBody(driver, _jsonLine(json)).encode();

/// [json] as the one line after an entry's head.
Uint8List _jsonLine(JsonObject json) => utf8.encode('${jsonEncode(json)}\n');

/// [rest], the bytes after an entry's head, as exactly one line of JSON:
/// UTF-8, one object, one newline at its end. Anything else throws a
/// [FormatException] naming [field].
JsonObject _oneJsonLine(Uint8List rest, String field) {
  final String text;
  try {
    text = utf8.decode(rest);
  } on FormatException {
    throw FormatException('$field: not UTF-8 after the head');
  }
  if (!text.endsWith('\n') || text.indexOf('\n') != text.length - 1) {
    throw FormatException('$field: not one line of JSON after the head');
  }
  try {
    return JsonObject.decode(text.substring(0, text.length - 1));
  } on FormatException catch (e) {
    throw FormatException('$field: not a JSON object: ${e.message}');
  }
}

/// [body]'s driver, read by is_logbook_vocabulary, and the one line of JSON
/// after it.
(DriverName, JsonObject) _readDriverHeadedBody(Uint8List body, String field) {
  final headed =
      DriverHeadedBody.parse(body) ??
      (throw FormatException('$field: no driver line'));
  return (headed.driver, _oneJsonLine(headed.rest, field));
}

UnitRun _runFromJson(JsonObject json, String field) =>
    UnitRun.parse(json.string('run')) ??
    (throw FormatException('$field.run: not a unit run'));

void _exactly(String field, JsonObject json, Set<String> keys) {
  final unexpected = json.keys.where((k) => !keys.contains(k));
  if (unexpected.isNotEmpty) {
    throw FormatException('$field: carries a key not expected here');
  }
}

T _at<T>(String field, T Function() read) {
  try {
    return read();
  } on JsonFieldException catch (e) {
    throw FormatException(
      '${e.path.isEmpty ? field : '$field.${e.path}'}: not ${e.wanted}',
    );
  }
}
