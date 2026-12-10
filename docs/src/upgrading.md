# Upgrading and Support

## Support

Since 3.0 the package is in maintenance. Patch releases fix defects and
keep the dependencies current; minor releases add to the surface below
without changing what is there. The file contract, the configuration
schema, the entry-point scripts and `RunAdapter` and, since 3.5.0, the
driver entry points declared public stay backward compatible within 3.x ([Design Principles](@ref)). Anything removed from that surface
first warns through at least one minor release, as everything 3.0 removed
did in 2.11. Where the contract records a writer's deviation from it, the
correction comes in a minor release if it changes what a consumer reads
from the tick-clock runs of the shipped scenarios, and in a patch release
otherwise; either way it is listed below.

The supported Julia versions are 1.12 and the current stable release; the
continuous integration runs the current release on Linux, macOS and Windows
and 1.12 on Linux. Defects are reported as issues of the
[repository](https://github.com/PaulGoG/DeepSpaceTelemetry.jl/issues), with the
run's `descriptor.toml` where a run is involved.

## From 3.6.1 to 3.6.2

The configuration schema and the scripts are unchanged, and so are the run
products of the twelve shipped scenarios. The run-directory contract gains
one form: an instant outside the years 0000 to 9999 is written to a table
with its whole year, and a sign before the year 0000. A consumer that parses
a year of four digits meets it only in a run whose record, or one of whose
gaps or label spans, reaches such an instant.
Configurations and inputs that 3.6.1 stopped on with an error of the
runtime, or took otherwise than they were written, are refused with a
`[CONFIG]` error that names the key; a value of an external series beyond
the range of `Float32` is refused with its file, column and row.

| 3.6.1 | 3.6.2 |
|---|---|
| a duration of 2⁶³ ms or more ends in an `InexactError`: the mission span, the initial downtime and the grace time in the validation; an event's onset, duration or recovery in the mission plan; the look-back and the delivery requirement in the metrology tables, after the run; a range whose round-trip light time is infinite in the receiver. Between 2⁵³ and 2⁶³ ms the value is taken as Float64 holds it, in steps of 2 ms or more | refused by its key from 2⁵³ ms on (2.5·10⁹ h, 1.04·10⁸ days, 9.0·10¹² s), as contact durations since 3.6.1 |
| a recorder capacity of 2⁶³ batches or more, or a log rotation size of 2⁶³ bytes or more, ends in an `InexactError`; between 2⁵³ and 2⁶³ the value is taken (`retention.log_rotate_mb = 1.0e10`) | refused by its key from 2⁵³ batches, or bytes, on |
| an integer key given a literal of 2⁶³ or more ends in an `InexactError` | refused by its key |
| a batch of 2⁶³ payload rows or more is accepted, and its row count wraps | refused |
| a contact pass, a schedule row, a low-latency period or a triggered period of half a millisecond or less is a window of no length | refused by its key |
| an instant outside the years 0000 to 9999 is written to a table by the last four digits of its year: the end of a generation gap of 7·10⁷ h, in the year 10 020, as `0020-07-25T10:00:00.0` in `events_tx.csv`, from which `masks/gaps.csv` is rebuilt without a row for the gap; a `[[labels]]` span that ends in the year 287 233 (row 3.6·10¹³ at 4 Hz) with the year 7233 in `label_spans.csv` | written with its whole year, and a sign before the year 0000 (`10020-07-25T10:00:00.0`); `TelemetryCore.read_table` reads it back; repeat where a consumer reads that instant |
| from row 9.2·10¹⁵ on the instant of a `[[labels]]` row wraps | refused where the end of its span, the instant of the row after it, lies 2⁵³ ms or more after the payload origin |
| the row of a marker 2⁶³ payload rows from the payload origin ends in an `InexactError` | refused from 2⁵³ rows on |
| at sample rates of about 10⁶ Hz and more, the label-span table of a run with a pass or a low-latency period that ends near 2⁵³ ms ends in an `InexactError` (from about 3·10⁵ Hz after a long initial downtime, or for an event whose onset, blackout and recovery each lie near that bound) | the instants are clipped to the mission record first; the rows are the same |
| an instant given as a string may lie in any year; near the end of the range of `DateTime` the mission ends before it starts, and a year of nine digits can come back as one of four | refused outside the years 0000 to 9999, and where the year is written with a sign or with more than four digits |
| `packet_loss.max_retries` near the end of the integer range, or a run of about 1.5·10⁹ batches or more, passes a storage budget on a product that wrapped | estimated, and refused over the budget |
| an external series in UTF-16 or UTF-32 passes the validation under the default column list and stops the run before its start with "Symbol name may not contain \0" | refused by the validation as not UTF-8 text |
| a UTF-8 series with a NUL character in the first cell of its first data row is read, where that column is not ingested | refused as not UTF-8 text: the encoding is judged by a NUL in the header row or in that cell |
| a finite value of an external series that rounds to an infinite `Float32` (beyond 3.4028235·10³⁸ in magnitude) enters the payload as an infinite sample | refused with its column and data row; repeat |
| a series whose column holds no numbers stops the run after its directory is made, which is left with `RUN_ABORTED` | the run stops before any directory exists, as for every other refusal of the configuration |
| `VirtualInstrument.read_external_series` returns a column twice for a name listed twice | refused, as by the configuration |
| the log says that an external series covers so many "mission days", counted from the payload origin | "days of payload", from the payload origin |
| a gap in generation whose end lies 2⁶³ payload rows or more after the payload origin (2.4·10⁹ h at 1.1·10⁶ Hz) passes the validation, and the run stops at its start with an `InexactError`, its directory left with `RUN_ABORTED` | refused by the validation where the emitter can reach the gap: it starts no later than one segment after the end of the mission or after the end of an earlier gap in reach. A gap out of reach is taken, and the run completes |
| a mission span that rounds to 0 ms passes the validation, and the run stops with a `[CLOCK]` error after its directory exists | refused by the validation |
| under the daily generator a `telemetry.session_duration_hours` of half a second or less is a daily window of no length, where neither the seasonal extension nor an exception gives it one | the same, with a warning |
| a `contacts.season_period_days` below about 10⁻³⁰⁵ days, with a seasonal extension under the daily generator, ends in a `DomainError` in the validation when the mission lies far enough from the peak day, and is accepted otherwise | refused by the validation where the seasonal phase overflows on some day of a year; the snapshot of a finished run is read as it ran |
| an integer literal beyond the range of Float64 passes a key that must be finite (`telemetry.sigmoid_steepness`) | refused by its key |
| the payload of more than 1024 listed columns at the largest run the estimate counts enters the disk estimate as a negative size | estimated |
| `Metrology.alert_latency_table` walks every step of the look-back asked, 2·10⁶ steps for 10⁵ h over batches of 3 min | walks as far as the record reaches; the table is the same |

A run made from an external series with a finite value beyond the range of
`Float32` holds infinite samples at those rows and should be repeated from a
corrected series. A run of 3.6.1 or earlier holds wrong years in its tables
where its snapshot gives a payload origin before the year 0000, or a mission
end, the end of a generation gap or the end of a `[[labels]]` span after the
year 9999; the tables themselves show a year of four digits and no sign
(`events_tx.csv`, `holes.csv`, `label_spans.csv`, and for a record that
leaves those years every table). Where the instant is the end of a
generation gap, `masks/gaps.csv` lacks the gap. Such a run should be
repeated.

The bounds on durations, counts, integers and the years of an instant are
enforced by the functions that read a configuration, and the snapshot of a
finished run is read by the same functions. A run directory of 3.6.1 or
earlier whose `config_snapshot.toml` holds a value that 3.6.2 refuses there
(a duration of 2⁵³ ms or more, a contact window that rounds to 0 ms, a
recorder of 2⁵³ batches or more) is therefore read with the same `[CONFIG]`
error by whatever needs that value. The settlement of a stranded run
(`complete_run`) and every entry of the post-processing read the settings
of `[simulation]`, `[physics]`, `[post_processing]`, `[ground]` and
`[retention]` before anything else: where the snapshot holds a refused
value in one of them (a mission span, an initial downtime, a batch span, a
grace time, a look-back or a delivery requirement of 2⁵³ ms or more, a
rotation size of 2⁵³ bytes or more, a mission epoch outside the years 0000
to 9999 or with a year written with a sign or more than four digits), the
directory
is not settled and not post-processed by 3.6.2 at all, whether or not a
stage uses the value; 3.6.1 took the durations and the size up to 2⁶³. A
refused value elsewhere fails the stage that needs it: for a pass of half a
millisecond or less the delivery table fails as one stage of the
post-processing, with the error in `supervisor.log`, `complete_run` still
settles the directory, and the run adapter opens it. Such a directory is
settled and post-processed with the release that wrote it. The bounds on the rows of a batch, on label and marker rows and
on the row of the end of a gap in generation, and the refusals of a mission
that rounds to nothing and of a season period without a finite phase,
belong to the validation of a live configuration and are not applied to a
snapshot: a label span of a snapshot is written as it is computed, with its
whole year where it ends after the year 9999. Where the instant of a row
leaves the range of the clock (about row 3.7·10¹⁶ at 4 Hz) the table is not
written right: its computation ends in an `InexactError` or, in a narrow
band below that, wraps. No shipped scenario holds any of these values.

## From 3.6.0 to 3.6.1

The run-directory contract, the configuration schema and the arguments of
the scripts are unchanged. Some inputs that 3.6.0 took, or stopped on with
an error of the runtime, are now refused with a `[CONFIG]` error, and some
results change. On the tick-clock runs of the twelve shipped scenarios the
tables, the batches, the PNG figures and the run records are byte-identical
to those of 3.6.0, wall-clock and provenance entries apart. A run made from
an input that 3.6.0 read otherwise than it was written (the rows marked
"repeat" below) should be repeated.

| 3.6.0 | 3.6.1 |
|---|---|
| a contact-schedule CSV with its header and no rows runs the daily contact window, without a message | refused; repeat |
| a schedule row with more fields than the header (a duration with a decimal comma) is cut to the header under a warning of the parser, and one with fewer is refused for a missing number | both refused as rows that cannot be read; repeat for the first |
| a schedule separated by semicolons or tabs is refused for the form of its instants, or, with instants given as dates, accepted and stopped later by a `MethodError` | refused: the file lacks the column `Start` |
| a schedule that cannot be opened, or in an encoding the parser cannot take (UTF-16), stops with a `SystemError` or an `ArgumentError` that does not name the key | refused with a `[CONFIG]` error under `contacts.schedule_csv` |
| `sample_rate × segment_duration_sec` between 2⁵¹ and 2⁵² samples is refused as not an integer where Float64 holds the integer product half a sample off, and from 2⁵² passes the grid test whatever it is; an infinite product ends in an `InexactError`, as do a run of 2⁶³ samples in the storage estimate and a contact or low-latency duration of 2⁶³ ms | refused with a `[CONFIG]` error: a segment from 2⁵¹ samples, a run from 2⁵³ samples or segments, a duration from 2⁵³ ms |
| an external series whose header pads `Amplitude` with spaces is refused when it is read if the column is named; under the default column list its first column is ingested in place of `Amplitude`, without a message | the column `Amplitude` is read; repeat a run made under the default list |
| of two columns of an external series whose names differ by padding or quotes at most, one is read: the first of two named `Amplitude`, the second of `Amplitude ` and `Amplitude` | refused by the validation and by the reader where the name is to be read (`Amplitude` under the default list, a listed name otherwise); a repeated name among the other columns changes nothing |
| a listed column whose name the parser also gives another column before it is read from that column, without a message: `Column2` under the header `Time,,Column2` (the unnamed second column), `N_1` under `N,N,"""N_1"""` or `N,N, N_1` (the second `N`) | read at the place of its name in the header; repeat |
| a column named in `physics.external_data_columns` is not found by the validation, and the configuration is refused, when the series is separated by semicolons or tabs, begins with an empty line or ends its lines with a carriage return alone: the validation splits the first line on commas, and the reader reads such a file | found: the validation and the reader judge the header as the parser reads it, and malformed quoting in the header row is a `[CONFIG]` error of both |
| a row of the external series with more fields than its header (a decimal comma) is read by its first fields under a warning of the parser | refused; repeat |
| a row of the external series with fewer fields than its header is read, under a warning of the parser, where the missing cell lies in a column that is not ingested | refused |
| `external_data_rows` of the provenance is the number of lines of the series less one: too large by the empty lines of the file and by the line breaks inside quoted cells, and 0 for lines ended by a carriage return alone; the `not_generated` hole of `masks/gaps.csv` and the record length of the run adapter follow it | the rows the reader ingests; repeat where the hole or the record length is used |
| `Metrology.discarded_batches` counts one batch too many for some runs whose emitter was restarted inside a recorder overflow, and one too few for some runs halted at the mission epoch after a pre-population that ended in overflow (and, with the epoch off the segment grid, for an emitter failure there) | the batches the emitter discarded; the batch that completes at the instant of a later emitter failure is counted whether or not it was discarded, as before |
| a supervisor whose directory a settlement closed before its mission phase ended writes the tables of an interrupted run and leaves `RUN_COMPLETE` alone | it withdraws the sentinel of the settlement before it post-processes, and names the settlement in `supervisor.log` |
| `complete_run` stops with a `KeyError` on an empty `clock_anchor.toml`, and reports a write dated ahead of its clock as written a negative number of seconds ago | the anchor counts as absent; a write dated more than a second ahead is named as such, and one dated ahead by less counts as a write of this moment |
| `complete_run` stops with an `InexactError`, whatever `force`, on a `RUN_ACTIVE` whose `pid` no `Int` holds | the sentinel names no owner |
| a settlement takes a directory whose supervisor ended its mission phase, or its post-processing, while the settlement judged it | refused, with nothing written; `complete_run.jl` then ends with status 1 |
| `complete_run.jl` ignores an option it does not know | refused with the usage line; a settlement that leaves the directory to another process, which 3.6.0 never did, ends with status 2 |
| the loss label of a session figure is placed by an estimate of its width: beside a period label in capitals it overlaps the note, and with a count of three digits it crosses the end-of-run rule where a gap would hold it | placed by the width it is drawn at |
| the note of a low-latency period runs under the loss label, or out of the axis, when the period label is long | the period label is cut, with an ellipsis, to the room left of the loss label |
| a session figure of a window that holds fewer than two whole hours carries one tick label or none | ticks every 30, 20, 15, 10, 5, 2 or 1 min (or seconds), three at least |
| `PlotTheme.annotation_width`, `PlotTheme.annotation_fraction` and `PlotTheme.AXIS_WIDTH_SHARE` estimate the width of an in-axis text | removed: `PlotTheme.text_width` and `PlotTheme.annotation_share` measure it |

A run that a second process settled while it was alive, with `force` or from
where its supervisor was not seen, is recognised under 3.6.0 by its log and
its tables: `supervisor.log` holds the lines of the settlement ("Completing
a stranded run") followed by those of the supervisor's own post-processing,
the directory holds tables under names ending in `#1`, and its terminal
sentinel is `RUN_COMPLETE`. Where the settlement had ended before the
mission phase did, its delivery table and its alert-latency table took the
last instant of the record for the end of the run; in either case its hole
feed holds the rows of the settlement. Such a run should be repeated. Under
3.6.1 the tables are those of the run and the log names the settlement; the
rows in the hole feed remain, so the run should be repeated where a consumer
follows it. A settlement made by 3.6.0 on a run of 3.6.1 does not take part
in this hand-over: a directory is settled with the release that ran it, or a
later one. The limits of the hand-over are stated with the lifecycle of a
run directory ([Availability Window & Lifecycle Sentinels](@ref)).

The statement of the accuracy of the transfer instants is corrected
([Link Capacity and the 24-Hour Requirement](@ref)): for a transfer that
starts in the pass where it completes, within 1 ms of the exact ones up to
1 s before the end of an 8-hour `sine` pass, not up to 0.3 s. No instant
changes.

## From 3.5 to 3.6

The configuration schema, the arguments of the scripts and the tables of a
run are unchanged. Two sentinels gain content: `RUN_ACTIVE` names the
process that holds the directory, and `RUN_POSTPROCESSING` carries the
supervisor's record once its mission phase has ended; a consumer that tests
their presence is not affected. `Supervisor.complete_run` takes a new
keyword, `idle_sec`, and the mission figures a new element, the end-of-run
rule. On the tick-clock runs of the twelve shipped scenarios four products
differ from those of 3.5.1, all of them session figures: day 0 and day 1 of
`drop_policy`, whose loss label moves to the right end of the axis, and
day 27 and day 28 of `long_30d_seasonal`, which no longer list "Recorder
capacity". Every other product is byte-identical, wall-clock and provenance
entries apart.

| 3.5.1 | 3.6.0 |
|---|---|
| `complete_run` refuses a directory with a write directly in it or in `plots/` within the last minute; a supervisor that writes elsewhere for longer, or that is stopped, is settled while it runs | a directory whose `RUN_ACTIVE` names a process alive on the same host is refused, however long it has been silent; the last write is read anywhere under the directory; a supervisor that the caller cannot see (another container, another machine) is guarded by the idle time alone, as before; `--force` skips both tests |
| a heartbeat file that cannot be removed ends the mission driver with an `IOError`, and the run as `RUN_ABORTED` | the file is reported and left; the run ends as it would have without it |
| a `sample_rate × segment_duration_sec` above 2²³ samples per segment is refused when its product in floating point lies one unit in the last place from the integer | accepted up to two units in the last place, at most a quarter of a sample |
| a contact-schedule CSV with a quoted or padded header, or with a byte-order mark, is refused | read |
| the run adapter passes on an unterminated last arrival row without its batch name on a run that has ended, and `arrival_events` fails on it | the row is left out with the warning for an incomplete row |
| "Recorder capacity" is listed in session figures with a recorder-full band, and in a summary whose buffer axis ends below the level | the entry stands where the guide is visible, in the mission summary |
| a figure whose axis runs on past the end of the run ends its curves there without a mark | a long-dashed rule, listed as "End of run" |
| the label "N lost this session" moves to the left end of the axis for a rule on a later day of the mission; both loss labels give way to rules that the figure does not draw | each takes a free end of its axis or a gap between the rules drawn on it |

A directory that a release up to 3.5.1 left with both terminal sentinels
belongs to a run that a second process settled while it was alive. Its
products are those of two passes: the hole feed holds the rows of the
settlement, among them holes that the completed run did not have;
whatever was computed while `RUN_ABORTED` stood takes the end of the record
for the end of the run, short of the horizon, so that the delivery table
can count fewer batches as due; and tables of the settlement remain under
names ending in `#1`. Such a run is repeated; on the tick clock the
scenario, the seed and the commit reproduce it.

## From 3.5.0 to 3.5.1

The run-directory contract, the configuration schema and the arguments of
the scripts are unchanged, and so is every product of the tick-clock runs
of the twelve shipped scenarios, wall-clock and provenance entries apart.
The corrections:

| 3.5.0 | 3.5.1 |
|---|---|
| `complete_run` settles a stranded run whose last metrics row lies within 1 % of the mission span of the horizon as `RUN_COMPLETE`, also when the heartbeat files show that its driver was killed, up to 7.2 h before the horizon of a 30-day mission; the metrology ends such a run at the nominal mission end, and the heartbeat files stay in the directory | a heartbeat file left in the directory decides first: the run is settled as `RUN_ABORTED` and ends at the last instant of its record, `Metrology.record_end`; the profile rule remains for a directory without a heartbeat file; `complete_run` removes the heartbeat files, and the driver removes them also when an exception ends it |
| the session figure of a run that ends inside a contact window, or that loses its receiver there for good, draws the capacity and the received counts to the end of the window | the capacity curves, the event layers and the legend end at the end of the run, the received counts at the end of the receiver's record; the axis keeps the span of the window |
| the mission summary of a run shorter than one hour draws the link capacity, the configured events and the markers up to the one-hour floor of its axis | they end at the end of the run; the axis keeps its floor, and the guide of the recorder capacity spans it |
| a shaded window narrower than the minimum band width at the edge of the axis, such as the failure at which the `abort` policy stops the clock, is drawn without a legend entry, and a recovery ramp of zero length is listed without being drawn | the legend lists the windows drawn, and only those |

A directory that an earlier release settled as `RUN_COMPLETE` although its
driver had been killed still holds a heartbeat file beside the sentinel,
and the pair identifies it; beside `RUN_ABORTED` a heartbeat file left by
an earlier release is of no consequence. The owner of a misjudged directory
settles it again by replacing `RUN_COMPLETE` with an empty `RUN_ACTIVE` and
running `complete_run.jl <RUN_ID> --force`, the new sentinel being a write
of the last minute.

This holds for a directory written up to 3.5.1 (`package_version` under
`[provenance.platform]` of its `config_snapshot.toml`). From 3.6.0 on a
heartbeat file can also stand beside `RUN_COMPLETE` because its removal
failed, which the `supervisor.log` of the run reports with a warning: such
a run is complete and stays as it is.

## From 3.4 to 3.5

The configuration schema and the arguments of the scripts are unchanged; the
versioned surface grows by the driver entry points of the third row. A
configuration of 3.4 runs as it is, unless `sample_rate × segment_duration_sec`
is not an integer, which is refused, a defect fix under the
[Design Principles](@ref), since such a run could not honour the row
contract:

| 3.4 | 3.5 |
|---|---|
| the mission summary and the session figures end the axis at the last row of the metrics profile: on a halted run (the recorder full from 07:10, stopped at 07:27) 17 min and the whole overflow are cut off, and on a complete run the last row precedes the end of the mission by the last quiet interval: on the shipped scenarios at most one batch period (10 min, or 2 h for the 2400 s segments), longer wherever the counters stay constant, as with a full recorder out of contact or in a scheduled generation gap | the axis reaches the end of the run, `Metrology.run_end`; the counters are held at their last values to the end of the receiver's record, `Metrology.receiver_end` (new); open spans close at the end of the run, an open recorder overflow at the end of generation; the profile on disk is unchanged; a run made before 3.4.0 keeps its axis at the last profile row; an interrupted run (`RUN_ABORTED`, written by `Supervisor.run_mission` when an exception ends the pipeline and by `Supervisor.complete_run` for a mission phase that did not end, or still active without `RUN_POSTPROCESSING`) ends at the last instant of its record, `Metrology.record_end` (new), a lower bound of the clock that leaves out `holes.csv`, which post-processing declares at the nominal end; the count of discarded batches of such a run without a `stop` row is the number the record proves, a lower bound; a pipeline that fails after a complete mission phase is taken to end at the last instant of its record, at most one quiet interval before the horizon |
| a `sample_rate × segment_duration_sec` that is not an integer: a warning, and a run with rounded segments, whose row tables (`masks/gaps.csv`, `holes.csv`, `label_spans.csv`) and `payload_row` stamps do not match the payload | refused before the run with a `[CONFIG]` error (to 10⁻⁹); the comments of the configuration files state the bound |
| the driver functions are implementation | `TelemetryCore.load_config`, `tick_configuration`, `validate_config`, `run_directory`, `DATA_ROOT`; `Supervisor.run_mission`, `complete_run`, `figure_backend_loaded`; `Sweeps.run_sweep`, `summarize_run`; `Masks.gap_table`; `Export.export_hdf5`, `hdf5_available`; `Publication.export_publication_figures`; `Metrology.run_end`, `record_end`, `generation_end`, `receiver_end`, `discarded_batches` are `public` and versioned with the file contract |
| a copy installed by Pkg writes runs under its package directory in the depot and warns; `Pkg.gc` removes them with the version | the default data root is `<first depot>/deepspacetelemetry/data`, outside the package directory, the same for every version and for an installed reader; `DEEPSPACETELEMETRY_DATA` and the `data_root` keyword override it; a checkout keeps `data/` of the clone |
| a run with `contacts.schedule_csv` keeps the key in its snapshot, and post-processing and readers read the file as it is later | `config_snapshot.toml` holds the passes as `[[contacts.passes]]` (`start`, `duration_hours`, in file order), `contacts.schedule_csv` emptied, and `provenance.schedule_csv_path` (the absolute path), `provenance.schedule_csv_bytes` and `provenance.schedule_csv_sha256`; post-processing and readers use the passes of the run, and `provenance.config_sha256` identifies the pass list; new helpers `TelemetryCore.schedule_csv_path` and `Supervisor.embed_schedule_csv!` |
| `Supervisor.complete_run` resolves the run ID under the default data root and leaves the sentinels of an ended mission phase as they are | `Supervisor.complete_run` gains the `data_root` keyword and marks an ended mission phase with `RUN_POSTPROCESSING` while it post-processes |

On the tick-clock runs of the twelve shipped scenarios the tables and the
PNG session figures are byte-identical to those of 3.4.0; the mission summary
of each changes by the extension of its time axis.

## From 3.3 to 3.4

The configuration schema and the arguments of the scripts are unchanged;
the file contract gains the `stop` event of `component_events.csv`. A
configuration of 3.3 runs as it is, except a rate pair whose transfer time
is zero or infinite, or whose rate is infinite, and a `max_batches_per_hour`
below 3600 / `floatmax(Float64)`, whose transfer time is infinite, which are
refused:

| 3.3 | 3.4 |
|---|---|
| the arrival instants under a shaped profile come from the midpoint rule with 60 s steps: up to 82 s late in the last two minutes of an 8 h `sine` pass; a transfer whose exact completion fell within the error of the rule before the end of a pass or the onset of a full blackout carried to the next pass or past the blackout | the instants of the accurate capacity integral, on the millisecond grid; within 1 ms of the exact ones up to 0.3 s before the end of an 8 h `sine` pass, and a few tens of milliseconds in its last 0.3 s, where the capacity left in the pass is below the tolerance of the quadrature |
| `component_events.csv` exists only after a component failure; a run stopped by `HALT` or by the `abort` policy leaves no mark of its end | the event `stop`: one row per component that was not down, at the final instant of the clock, on a run that stops before its horizon; the file then exists also without a failure; a run that reaches its horizon has none, and a killed process leaves none |
| a `HALT` that appears during the emitter's turn at an instant lets it leave at that instant after generating the segment due there | the emitter tests its stop condition once per clock instant, before the segment due there; a `HALT` that appears during its turn takes effect at its next wakeup, one segment later |
| on a halted run and on a run with an emitter failure inside a recorder overflow, `discarded` and `fraction_within_resolved` count to the nominal mission end, the outage inside an overflow is counted, and `Due` and the Kaplan–Meier censoring refer to the nominal end | the end of the run, `Metrology.run_end`, in place of the nominal end for `Due` and the censoring; the discarded batches are counted in whole batches per piece up to `Metrology.generation_end`, the outages of the emitter left out; a run without `component_events.csv` gives the products of 3.3; a run of 3.3 post-processed again holds no `stop` rows, so a halted one is evaluated as before, while an emitter failure inside an overflow, or both components down, are evaluated as on a run of 3.4; the gap table and `holes.csv` keep the nominal mission end |
| the last line of a feed without newline on an ended run: left out | read when it is a complete row of the feed (a row cut within the decimals of its last instant, or the digits of its last count, has that form), and a lone line when it is the feed's header; left out with a warning when it is not, once per size of the file for a cursor, and read once the producer completes it |
| a rate beyond the integer range (10³⁰ batches/h): an `InexactError` in `validate_config`, or in the mission banner after the run directory existed; a rate pair whose ratio underflows to a transfer time of zero aborts the run in the receiver; an infinite transfer time (an infinite on-board rate, a `max_batches_per_hour` below 3600 / `floatmax`) runs without delivering a batch | the rate validates and runs; a transfer time of zero or infinity, or an infinite rate, is refused with a `[CONFIG]` error that names the keys |
| `ChannelEffects.transfer_completion(...; step_sec)`, `ChannelEffects.linear_fill_time` | removed; they belong to the implementation, outside the versioned surface; `ChannelEffects.capacity_integral` gives the integral |

On the tick-clock runs of the ten shipped scenarios with a `flat` profile
the products are byte-identical to those of 3.3.2, wall-clock and
provenance entries apart. In `backlog_recovery_sine` and
`abstraction_gaussian_peak` the arrival instants of 1427 of 1492 and 921 of
1017 rows move, by 9 and 17 ms in the median, at most 0.52 and 0.33 s, and
the tables, masks and figures derived from them change. The headless
package depends on QuadGK now: an existing clone runs `Pkg.resolve()` in
every environment that takes a package by path or holds the headless
package (the root, `headless`, `scripts`, `docs`, `bench`, `test`, `deploy`,
`headless/test`).

## From 3.3.1 to 3.3.2

The run-directory contract and the configuration schema are unchanged. A
configuration or a sweep argument that 3.3.1 accepted outside the documented
schema, or recorded without applying it, may now stop before the run:

| 3.3.1 | 3.3.2 |
|---|---|
| `inf` for a key converted to an instant, a period or a count, or for `sigmoid_steepness` under the sigmoid profile: an `InexactError`, before the run or during it, or the mission aborted (the range) | refused with a `[CONFIG]` error that names the key; `inf` for a key the configuration does not use (`low_latency_after_hours` without a low-latency period, `recovery_hours` of a generation event) passes as before |
| a value that is no array in place of an array of tables: `events = ""` read as no events | refused; `events = []` is no events |
| a section that is no table: a `MethodError`, or, for `[provenance]` and `[payload]`, accepted; in a sweep, a `post_processing.publication` that is no table, in the file or by `--set`: a `MethodError` | refused by name, also by `--tick` and by a sweep, which read `[simulation]` before the configuration check |
| `run_sweep.jl --seeds a:step:b` ran `a:b` | runs the stepped range |
| `--set` of a key outside the schema or of `[provenance]`: the runs kept the default; `--set disruption.events=`, an empty value for an array of tables: the runs lost the list | refused |
| `--set` of a key the sweep sets for every run (`simulation.rng_seed`; `generate_mask_timeline`, `state_raster`, `session_figures` and `hdf5_export` of `[post_processing]`; `post_processing.publication.enabled`): recorded in `sweep.toml` and overwritten | refused |

The products of a run that 3.3.1 completed are unchanged except where the
changelog lists a fix: a transfer that fills its contact window, the marker
latency over data the recorder discarded, and the count of discarded
batches.

## From 3.2 to 3.3

The simulator is now the package `DeepSpaceTelemetryHeadless`
([Headless Package and Containers](@ref)). The main package re-exports its
modules under the same names, so code that loads `DeepSpaceTelemetry`
reaches them as before. What changes for a user of 3.2:

| 3.2 | 3.3 |
|---|---|
| `Metrology.plot_alert_latency`, `Metrology.plot_delivery_delay` | `MetrologyFigures.plot_alert_latency`, `MetrologyFigures.plot_delivery_delay`; the tables stay in `Metrology` |
| the HDF5 export loads with the package | an extension of the headless package, loaded with `HDF5`; the main package loads it, and `Export.hdf5_available()` tells whether it is there |
| `events_rx.csv`: the `SimTime` of `ingested`, `retry` and `lost` is the start of the transfer | the completion instant of the transfer; delivery delays and alert latencies grow by about one transfer time, more where a transfer spans the end of a pass |
| `alert_latency.csv`: a row where a window completed under both doctrines | a row wherever a live event's window lies within the run; on the added rows `N_Alerts = 0` and the complete-case quantiles are `NaN`; the Kaplan–Meier columns follow the existing ones |
| `Export.HDF5`, `Export.ensure_group`, `Export.write_column!`, `Export.write_table!`, `Export.write_mask_timeline!`, `Export.write_provenance!` | moved into the extension `DeepSpaceTelemetryHeadlessHDF5Ext`; `Export.export_hdf5` is the interface |
| `Receiver.ServicePacer`, `Receiver.serve_slot!` | removed |

The configuration schema and `RunAdapter` are unchanged; a configuration of
3.2 runs as it is.

## From 2.x to 3.0

When 3.0 rejects a configuration, the `[CONFIG]` error names the key and its remedy. The changes:

| 2.x | 3.0 |
|---|---|
| `post_processing.expand_to_pointwise_masks`, `target_event_rows`, `masks/pointwise_mask_*.csv`, the HDF5 group `masks/pointwise/`, `scripts/postprocessing/apply_telemetry_mask.jl`, `standalone_mask_expander.jl`, `Masks.expand_pointwise_mask` | removed; `RunAdapter.delivered_rows(run; at)` returns the delivered payload rows at any mission instant as row intervals, exact across generation gaps, where the masks placed batches by position |
| `RunAdapter.GapTracker`, `declare!`, `open_gaps` | removed; `RunAdapter.declared_holes` reads `holes.csv`, and `RunAdapter.FeedCursor(run, :holes)` follows it by byte offset |
| `RunAdapter.MINIMUM_PRODUCER_VERSION` = 2.1.0 | 2.6.0: runs of earlier producers, without `holes.csv` and `label_spans.csv`, open only with `open_run(run; minimum_version)` lowered, and the readers no longer derive their missing parts; a batch without a `payload_row` stamp (producers before 2.1.0) is an error |
| `storage.onboard_capacity_days` | `telemetry.onboard_capacity_days`; the snapshot of an earlier run is still read |
| `supervision.watchdog_sec` | removed (no effect since 2.8.0) |
| `storage.bytes_*` | removed; `[storage]` holds `max_storage_gb`, `max_file_count` and `max_ram_gb` |
| keys retired at 1.0.0 (`simulation.test_duration_sec`, `simulation.max_storage_gb`, `physics.signal_injection_probability`, `post_processing.generate_batch_matrix`, the `[disaster]` section) | no longer recognized: `validate_config` warns that they are ignored |
| `descriptor.toml` `schema = "deepspacetelemetry-run/1"` | `"deepspacetelemetry-run/2"`: the point-wise masks are gone from the run directory |

The shipped scenarios took this form in 2.11, so a configuration derived
from one of them since 2.11 needs no change. The products of a run are
otherwise those of 2.11.
