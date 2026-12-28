# Changelog

## 0.11.0

- `OtherDriverProcessServing.streamsModelText`: whether a model driver's
  process can write a call's text in pieces while the call is answering.
  Written as `"streamsModelText": true`, and left out when it can't; any
  other value is refused.
- `PreparingDriverUnitTakeLoop`, as 0.9.2 has it, now on the main line. It
  takes `onCaughtUp`, as `DriverUnitTakeLoop` does.
- Fixed since 0.9.2, in `PreparingDriverUnitTakeLoop`: a `prepare` that
  throws before returning a future is reported and asked again, and no
  longer ends the process; what `prepare` answered is no longer kept in
  memory until close; and a second `close` waits for the values the first
  is still releasing.
- Breaking: `Driver`, `FileDriver`, `ProgramDriver`, `WebDriver` and
  `ModelDriver` are in is_driver_vocabulary, and not exported here. There,
  `ModelDriver.named` is `ModelDriver.declared`, for a name already known
  to be a model driver's.
- Moved to is_logbook_vocabulary ^0.12.0, is_logbook_client ^0.17.0,
  is_outcome_vocabulary ^0.6.0 and is_program_request_vocabulary ^0.9.0.

## 0.10.0

- Breaking: a subscription that ends with no failure, as when the
  logbook restarts, is reported as the new `TakeLoopProblem`
  `SubscriptionEnded` before the loop waits and subscribes again, so
  `writeProblemToStderr` leaves one journal line per reconnect. A close
  ends the subscription without reporting it. An exhaustive switch over
  `TakeLoopProblem` needs a case for it.
- `onCaughtUp`, a new parameter, is told each time a subscription, the
  first included, has read its backlog, with the last entry seen: the
  proof the logbook is serving the unit again. Its default,
  `writeCaughtUpToStderr`, writes `caught up after <hex>`, so the journal
  shows each reconnect's end and its recovery with no driver code.

## 0.9.2

- `PreparingDriverUnitTakeLoop<A, O, P>`, a take loop that asks a
  `PreparesTakes<A, P>` about each allowed action before it first sends
  the take. `prepare` answers `Ready(prepared)` (take, then perform with
  it), `NotYet(why)` (leave the allow untaken, prepare again after a
  wait) or `Refuse(why)` (take, write `NothingRan(why)`, never perform).
  A take that lands shows the allow's trajectory was open after the
  value was prepared.
- `perform` gets a `WhoTook<P>`: `ThisProcessTook(prepared)`, or
  `EarlierProcessTook()` for the standing duty's rerun of a read, which
  is never prepared for.
- The prepared value is held on the chain across every retry of the take
  and released once by the loop: when the action has been performed,
  before its outcome is written; when the allow is extended by anything
  but this process's take; when the take is refused because the
  trajectory closed, its mission ended or the allow expired; or at close.
  A take refused for anything else, or given up at a hole, keeps it,
  since an earlier send may have landed.
- An exception from `prepare` is reported as `PrepareFailed` and prepare
  is asked again after a wait. Closing ends a prepare still running and
  releases a `Ready` it answers later.
- New problems: `PrepareFailed`, `NotYetPrepared`, `ReleaseFailed`.
- `DriverUnitTakeLoop<A, O>` is unchanged: a unit with nothing to prepare
  sends, acts and writes exactly as in 0.9.1.

## 0.9.1

- Moved to is_program_request_vocabulary ^0.8.0, on the 0.9 line, so
  r4.1's drivers resolve. The loop reads only its `ProgramName` and
  `ProgramsFolder`, which 0.8.0 leaves unchanged, so nothing else changes.

## 0.9.0

- Breaking: moved to is_trajectory_os_user_vocabulary ^0.4.0, whose OS
  user names start with an agency (`enspyr-suit-3`; `root` alone has
  none). A suit's program and file drivers are named for their OS users,
  `<agency>-program-driver-<suit>` and `<agency>-file-driver-<suit>`
  (`<agency>-program-driver-root` on a one-user box), built and read by
  that package. `ProgramDriver` and `FileDriver` hold a `ProgramDriverUser`
  and a `FileDriverUser` in place of a `Suit` (`suit` reads it back), and
  `ProgramDriverProcessServing` takes `user:` in place of `suit:`.
  `programDriverOf`, `suitOfProgramDriver`, `fileDriverOf` and
  `suitOfFileDriver` are gone: use `ProgramDriver(user).name` and
  `ProgramDriver.named(name)?.suit`, and the file driver's the same. The
  driver names on the wire change with infra's unit templates and sender
  table.

## 0.8.0

- Breaking: `ProgramDriverProcessServing` carries a required
  `programsFolder`, the absolute folder its installed programs are read
  from, as is_program_request_vocabulary ^0.7.1's `ProgramsFolder`; the
  flight director names each allowed run's file in it. On the wire its
  serving JSON is exactly `run`, `installedPrograms` and `programsFolder`,
  so a 0.7.0 reader refuses a 0.8.0 entry and the reverse.

## 0.7.0

- Breaking: moved to is_program_request_vocabulary ^0.7.0, whose
  `ProgramName` this package's API exposes. `ProgramName.parse` now also
  refuses a lone surrogate or a noncharacter, so such a name in a program
  driver's `installedPrograms` is a `FormatException`, as any other invalid
  name already was.
- Breaking: moved from is_pool_user_vocabulary ^0.2.0 to its renamed
  successor is_trajectory_os_user_vocabulary ^0.3.0. `Suit` keeps its name,
  wire form and parse, but it is a different type from the old package's.

## 0.6.0

- Breaking: moved to is_logbook_vocabulary ^0.11.0 and is_logbook_client
  ^0.16.0, and in development to is_logbook ^0.17.0. The vocabulary renames
  `Kind.airlockDecisionOnAction` to `Kind.flightDirectorDecisionOnAction`
  (`flight-director-decision-on-action`) with no alias; this package never
  names it, and its types are different from 0.10.0's.
- The docs name the decider the flight director, as the vocabulary now
  does, and the README names is_logbook_vocabulary in place of
  is_logbook_format.

## 0.5.0

- Breaking: moved to checked_json ^0.7.5, is_logbook_client ^0.15.0,
  is_outcome_vocabulary ^0.5.0 and is_program_request_vocabulary ^0.6.0
  (which renamed `ExecResult` to `RunResult`; this package never names it).
  is_logbook_format is replaced by is_logbook_vocabulary ^0.10.0, whose
  types the client now uses; the names this package uses are the same.
- checked_json 0.7 writes an object's keys sorted, so a serving entry's JSON
  now puts `installedPrograms` before `run`. Readers take either order.
- Breaking: `ReadsAndWritesTakeEntries.outcome` may now throw an
  `Exception`, such as checked_json 0.7 refusing an output that holds a
  noncharacter. The loop reports it as `OutcomeUnencodable`, a new
  `TakeLoopProblem` subtype, and records a fixed outcome of the same truth
  in its place: `unencodableNothingRan` for a `NothingRan`,
  `unencodableAfterRunning` (a `StoppedPartway`) for any other. So a take
  whose action ran is still recorded; before, the throw lost the record.
  When the fixed outcome can't be built either, nothing is recorded and the
  loop reports `OutcomeLost`, another new subtype.
- Moved to is_content_id ^0.2.1, and in development to is_logbook ^0.16.0,
  test ^1.34.0 and is_lint_rules ^0.1.11.

## 0.4.0

- Breaking: the driver-process entry types moved here from is_airlock_api,
  whose last version is 0.43.0: `WhyAnUntakenAllowEnded`, `UnitRun`,
  `ServiceResult` (`KnownServiceResult` with `SystemdServiceResult`,
  `UnrecognisedServiceResult`), `Driver` and its four cases, the program and
  file driver name functions, `DriverProcessServing` and
  `DriverProcessStopped`. Every driver writes these through this package, so
  import them from `package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart`.
  The bytes they write and read are unchanged. This package no longer
  depends on is_airlock_api.
- Breaking: moved to is_logbook_format ^0.9.0, is_logbook_client ^0.14.0
  and is_outcome_vocabulary ^0.4.0. `EntryToWrite.kind` and `WritesEntry`'s
  kind are now `SenderWritableKind`, and `TakeNonce` comes from
  is_logbook_format. The dependency on is_driver_version_check is dropped:
  it held only `TakeNonce`.
- A take or an outcome refused for a `hole` in its chain is sent again after
  a wait, where it was dropped as final: a hole, an entry whose stored bytes
  were lost, heals when someone holding them resends them. An outcome is sent until the loop closes, since
  its action has run. A take is sent for `giveUpOnHoleAfter` of waits, a new
  constructor parameter, a day by default, then reported as `HoleNotHealed`.
- The refusals sent again are named here (`taking-driver-process-alive` and
  `hole`), not read from is_logbook_format's `WriteRefusal.retryLater`, so a
  new format version can't change what this loop resends. `not-yet` stays
  final: a take loop never writes what it refuses.
- Breaking: a send of a take answered with a final refusal is reported as
  `TakeRefused`, where it was dropped silently. `TakeRefused` and `HoleNotHealed` are new
  `TakeLoopProblem` subtypes, so an exhaustive switch over it needs both.

## 0.3.3

- Moved to is_airlock_api ^0.39.0, the airlock's crash-loop fix. This
  package uses only its `DriverProcessStopped`, which is unchanged.

## 0.3.2

- When `perform` throws, the outcome written to the logbook names only
  the exception's type (`the driver threw FileSystemException`), no longer
  its text, which may quote the action's input. `ActionFailed` still
  hands `onProblem` the whole exception, in this process.
- New: `package:is_driver_unit_take_loop/driver_process_stopped.dart`,
  the driver unit's stop hook, the same as 0.2.3's on this line. Its
  `main` writes `driver-process-stopped` (is_airlock_api's
  `DriverProcessStopped`) for `DRIVER_NAME`, the run in `INVOCATION_ID`
  and systemd's `SERVICE_RESULT`, to `LOGBOOK_WRITE_SOCKET`. A result not
  in systemd's form is recorded as `unknown`. A send with no answer, a
  failed one, or a refusal that may heal is sent again, four times with
  7.5 seconds of waits between. With is_logbook_client's 10-second answer
  timeout on each of the five sends, the hook can take 57.5 seconds, so
  the unit's `TimeoutStopSec` must allow that. Exits 0 once recorded, 1
  when the logbook doesn't record it, and 78, before sending anything,
  when `DRIVER_NAME`, `INVOCATION_ID` or `LOGBOOK_WRITE_SOCKET` is
  missing, empty or malformed (the socket must be an absolute path with no
  NUL that fits `sun_path`: 107 bytes on Linux, 103 on macOS), or
  `SERVICE_RESULT` is missing or empty. A driver ships it as its own
  `bin/stopped.dart`:
  `export 'package:is_driver_unit_take_loop/driver_process_stopped.dart'
  show main;`, and its unit runs that as `ExecStopPost=`.
- Depends on is_airlock_api ^0.38.0 and is_logbook_format ^0.5.2.

## 0.3.1

- Moved to is_driver_version_check ^0.5.0, so a driver that reads its own
  version with the new `UnitName` (the whole service name, and suit
  drivers under `intersyntactic.slice`) can use this loop too. The loop
  uses only its `TakeNonce`, which is unchanged.
- Tests run against is_logbook ^0.11.0.

## 0.3.0

- Moved to is_outcome_vocabulary ^0.3.0 and is_logbook_client ^0.12.0,
  which bring checked_json ^0.6.0.
- Breaking: `DriverUnitTakeLoop` and `ReadsAndWritesTakeEntries` take
  `O extends Object`, as is_outcome_vocabulary's `Outcome` now does. An
  outcome's output type can't be nullable.
- The standing duty's `StoppedPartway` with what was done unknown is now
  written with no `done` key, where it was `done: null`. That's
  is_outcome_vocabulary 0.3.0's `toJson`, for a driver whose `outcome`
  uses it.

## 0.2.1

- A take or an outcome refused `taking-driver-process-alive` is sent again
  after a wait, the same as one with no answer: another driver process of
  the unit holds the chain and is still alive, and the logbook accepts the
  write once that process has ended. A take stops being retried once the
  allow is extended. Every other refusal is still final.
- Each wait between retries now ends by its own completer. Before, every
  retry added a listener to a future that completes only at `close`, so
  listeners built up for the whole driver process during a long outage.

## 0.2.0

- Renamed from is_allowed_action_taker. `AllowedActionTaker` is now
  `DriverUnitTakeLoop`, `TakerProblem` is `TakeLoopProblem`, and
  `readTake`'s `byThisMember` is `byThisUnit`. The library is
  `package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart`. Nothing
  keeps the old names.
- The words follow: a pool is a driver, a pool member is a driver unit,
  and one run of a unit is a driver process.
- The loop drops what it holds for a chain once nothing more can happen to
  it: its take has an outcome, or another unit's take or the airlock's
  outcome extends the allow. It holds nothing for entries that aren't this
  unit's. `openChains` says how many it still holds.
- On is_driver_version_check ^0.4.0 (was is_driver_release_check; its
  `TakeNonce` is unchanged), is_logbook_client ^0.11.0 and
  is_logbook_format ^0.5.0.

## 0.1.0

- `AllowedActionTaker`: writes the pool's serving entry once, as a root,
  before it first subscribes, and takes nothing until it lands; then
  subscribes as a pool member, takes each allow to its pool with this
  life's `TakeNonce` (made by the taker, never passed in), marks a take
  acted on before the effect, handles each answer to a take, runs the
  standing duty for an earlier life's takes, and retries outcome writes.
  After every reconnect it reads the backlog before taking anything.
- `close()`: stops every retry, including one waiting between attempts,
  and completes only once nothing is in flight, never throwing. An action
  already running finishes and its outcome is tried once; a take answered
  after `close()` is not acted on. Await it before exiting.
- `ReadsAndWritesTakeEntries`: the bodies, including `serving`. Each driver
  writes its own from is_airlock_api's types; this package doesn't depend
  on it.
- `ServingRefused`, thrown by `run` when the logbook refuses the serving
  entry.
- `TakerProblem`s, handed to `onProblem`: the serving entry unanswered, an
  entry the implementation threw on reading (`EntryUnreadable`, skipped),
  an outcome refused, an action that threw, a take on a decision this
  member can't read, a subscription interrupted.
- On is_logbook_client ^0.10.0, is_logbook_format ^0.3.0 and
  is_driver_release_check ^0.3.2.
