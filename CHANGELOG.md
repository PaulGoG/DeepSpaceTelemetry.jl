# Changelog

Notable changes to DeepSpaceTelemetry. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versioning follows
[Semantic Versioning](https://semver.org/).

## [Unreleased]

Corrections of the minors that the review of 3.6.1 left open. The run
products of the twelve shipped scenarios are unchanged. The changes concern
configurations and inputs that are now refused by name where they ended in
an error of the runtime, entered the payload or a table otherwise than they
were written, or passed a budget they exceed. The bounds on durations,
counts, integers and the years of an instant are enforced by the functions
that read a configuration, which also read the snapshot of a finished run: a
run directory whose snapshot holds such a value is read with the same error
by the stage that needs it (upgrade notes). The bounds on the rows of a
batch, on label and marker rows and on the row of the end of a gap in
generation, the refusal of a mission that rounds to nothing and that of a
season period without a finite phase are those of the validation of a live
configuration.

### Fixed
- A configuration value that becomes an instant or a period of the mission
  clock is refused by its key from 2⁵³ ms on (2.5·10⁹ h, 1.04·10⁸ days,
  9.0·10¹² s), as the contact and low-latency durations have been since
  3.6.1: `simulation.mission_days`, `mission_wall_seconds` and its product
  with `speed_up`, `initial_downtime_days`, the round-trip light time of
  `telemetry.range_million_km`, the span of a batch
  (`physics.batch_size × segment_duration_sec`), `retention.grace_hours`,
  `post_processing.alert_lookback_hours` and `delivery_requirement_hours`,
  and the `start_day`, the
  `duration_hours` and, for a link event, the `recovery_hours` of a
  disruption event. Beyond 2⁶³ ms such a value ended in an `InexactError`:
  in the validation, in the mission plan after the validation had accepted
  the configuration (the events), in the receiver (a range whose light time
  is infinite), or in the metrology tables after the run (the two
  post-processing spans). Two counts are bounded likewise:
  `telemetry.onboard_capacity_days` is refused where the recorder would
  hold 2⁵³ batches or more, and `retention.log_rotate_mb` from 2⁵³ bytes
  on; both ended in an `InexactError` from 2⁶³.
- An integer key whose value does not fit 64 bits is refused by its key.
  The TOML parser reads such a literal as a wider integer, and from 2⁶³ on
  every integer key (`physics.batch_size`,
  `simulation.rng_seed`, `telemetry.max_inflight_batches`,
  `packet_loss.max_retries`, `supervision.max_restarts`,
  `storage.max_file_count`, `post_processing.session_figures_max`, the row
  indices of `[[labels]]`) ended in an `InexactError`.
- A batch of 2⁶³ payload rows or more (`physics.batch_size` times the
  samples of a segment) is refused by the validation: the row count of a
  batch, an integer product, wrapped.
- An instant outside the years 0000 to 9999 is written to the tables of a
  run with its whole year, and with a sign before the year 0000
  (`10020-07-25T10:00:00.0`). The format wrote the last four digits of such
  a year, without its sign: the end of a generation gap of 7·10⁷ h, which
  the emitter logs ahead of the clock in the year 10 020, was written to
  `events_tx.csv` as the year 0020, and a `[[labels]]` span ending in the
  year 287 233 (row 3.6·10¹³ at 4 Hz) to `label_spans.csv` as the year
  7233. The gap table is rebuilt from that log: it read the end of the gap
  back as the year 20, before its start, and `masks/gaps.csv` of such a run
  held no row for the gap. A run whose own record leaves those years, which
  the validation accepts, wrote every table that way: a mission from
  9999-12-31 continued in the year 0000, and `Supervisor.mission_ended` no
  longer held for it. `TelemetryCore.read_table` reads the whole year back,
  and the run adapter takes such an instant in an unterminated last row for
  complete. A consumer that parses a year of four digits meets the new form
  in such runs only.
- The instant of a payload row is computed in floating point. As an
  integer, a thousand times the row wrapped from 9.2·10¹⁵ rows on: row 10¹⁶
  at 4 Hz gave an instant 67 million years before the origin. Rows below
  2⁵³ give the same instants as before. A `[[labels]]` row is refused where
  the instant of the row after it, the end of its span, lies 2⁵³ ms or more
  after the payload origin, and a marker where it lies 2⁵³ payload rows or
  more from it; the row of a marker ended in an `InexactError` from 2⁶³.
- The label-span table clips the instants of an event, a pass or a
  low-latency period to the mission record before it converts them to
  payload rows. At sample rates of about 10⁶ Hz and more, a window that
  ends near the bound of a duration put its row beyond 2⁶³ (at lower rates
  after a long initial downtime, or for an event whose onset, blackout and
  recovery each lie near that bound: from about 3·10⁵ Hz), and the table
  ended in an `InexactError`: a low-latency period of 2.4·10⁹ h at
  1.1·10⁶ Hz, for one. The rows written are unchanged.
- An instant of the configuration (`simulation.start_sim_time`, the time of
  a marker, the start of a pass or of a low-latency period) outside the
  years 0000 to 9999 is refused, and so is one whose year is written with a
  sign or with more than four digits. A string could hold any year: with an
  epoch near
  the end of the range of `DateTime` the end of the mission preceded its
  start, and a year of nine digits could come back as one of four.
- The storage estimate takes two products in floating point that it took
  as integers. With `packet_loss.max_retries = 4611686018427387904` the
  product with the batch count wrapped: the event logs of a run of 60
  batches were estimated at 19 kB and the run passed the disk budget; the
  largest 64-bit integer ended in an `InexactError`. From about 1.5·10⁹
  batches on the product of metrics rows and batches wrapped: for 20 days
  of batches of 1 ms the replay RAM came out negative and passed its
  budget, and the budget of the figure stage refused the run in its place.
  Both are now estimated, and refused over their budgets.
- A contact pass, a row of a contact-schedule CSV, a low-latency period or
  the period a marker triggers whose duration rounds to 0 ms (half a
  millisecond, 1.388·10⁻⁷ h, or less) is refused by its key. It was taken as
  a window that opens and closes at one instant. The delay of a triggered
  period may still round to zero.
- An external series in UTF-16 or UTF-32 is refused by the validation, under
  `physics.external_data_path`, as not UTF-8 text. Its header, read as text
  with NUL characters in it, passed the validation under the default column
  list, and the run stopped before its start with
  "Symbol name may not contain \0". The encoding is judged by the header
  row and the first cell of the second row as the parser reads them. A
  compressed series is read as before, and so is one with a NUL character
  in a cell of text, unless that cell is the first of its first data row.
- A finite value of an external series that rounds to an infinite `Float32`
  (the largest is 3.4028235·10³⁸) is refused with its column and its data
  row. It entered the payload as an infinite sample. `NaN` and infinite
  cells written as such are passed on as before, as is a literal beyond the
  range of `Float64`, which the parser reads as infinite; a value of
  7·10⁻⁴⁶ or less in magnitude rounds to zero; and a column of `true` and
  `false` gives ones and zeros.
- A series that the reader refuses when it ingests it (a column that holds
  no numbers, a value beyond `Float32`) stops the run before its directory
  is made: the payload is read first. On 3.6.1 a column that holds no
  numbers stopped the run with the same error after the directory existed,
  and left it behind with `RUN_ABORTED`, its snapshots and three logs.
- `VirtualInstrument.read_external_series` refuses a column name listed
  twice, as the configuration does. A direct call returned the column twice.
- The error of the provenance stamp for an external series that the parser
  cannot count names `physics.external_data_path`. A row with more or fewer
  fields than the header passes the validation, which reads the header, and
  is met there.
- The log line on the coverage of an external series counts from the
  payload origin and says so. It gave days from the payload origin as
  mission days: after an initial downtime of one day, a series of 1.5 days
  was said to be padded with zeros "from day 1.5 on", which is mission day
  0.5.
- The log line of a settlement that withdraws its sentinel no longer gives
  the end of the supervisor as the cause: the settlement finds the other
  terminal sentinel and cannot tell which process left it.
- A gap in generation (a disruption event with `affects = "generation"`)
  that the emitter can reach and whose end, taken one segment later, lies
  2⁶³ payload rows or more after the payload origin is refused by the
  validation. The emitter opens a gap when its content clock stands in it,
  logs the end of the gap, rounded up to the segment grid, at once, and
  sets its clock there, where the next gap may open in turn, also one that
  starts after the end of the mission; the hole feed and the gap table
  record the row of each end. A gap is in reach when it starts no later than
  one segment after the end of the mission or after the end of an earlier
  gap in reach. A gap of 2.4·10⁹ h at 1.1·10⁶ Hz passed the validation, and
  the run stopped at its start with an `InexactError`, its directory left
  with `RUN_ABORTED`, whether or not the gap could open. Below that count
  the run completes, with the ends of its gaps written in whole years; a
  row beyond 2⁵³ is exact to the last place of a Float64 (1024 rows near
  2⁶³). The warning that an event after the end of the mission never fires
  is not given for a gap in reach, which is announced as such.
- A mission span that rounds to 0 ms (half a millisecond, 5.78·10⁻⁹ days, or
  less) is refused by the validation. It passed, and the run stopped when
  its clock was made, with a `[CLOCK]` error, after its directory existed.
- A `contacts.season_period_days` so short that the seasonal phase
  overflows on some day of a year is refused by the validation, where the
  daily generator applies a seasonal extension: below 2π d / 1.8·10³⁰⁸ days, d
  the largest distance of a day of the year from
  `contacts.season_peak_day_of_year` (6.8·10⁻³⁰⁶ days for the default peak
  day, 1.28·10⁻³⁰⁵ at most). The validation ended in a `DomainError` when a
  day it evaluated lay that far from the peak day, and accepted the
  configuration otherwise. The snapshot of a finished run is read as it ran.
- `Metrology.alert_latency_table` walks its look-back grid as far as the
  record reaches. It walked the whole grid asked: at
  `post_processing.alert_lookback_hours = 100000` over batches of 3 min, two
  million steps and 256 MB of allocations for a table of seven rows; a
  look-back at the bound of a duration over batches of 10 min is a grid of
  1.5·10¹⁰ steps. The table is unchanged.
- A number given as an integer literal beyond the range of Float64 is
  infinite to a key that must be finite, and refused. The test ran before
  the conversion, and `telemetry.sigmoid_steepness` took such a literal as
  an infinite steepness.
- The storage estimate takes the payload bytes in floating point. Samples
  times columns, as integers, wrapped from 2⁶³ on (more than 1024 listed
  columns at the largest run the estimate counts), and the payload entered
  the disk estimate as a negative size.

### Changed
- Under the daily generator the validation warns of a
  `telemetry.session_duration_hours` that rounds to 0 s (half a second,
  1.388·10⁻⁴ h, or less): the daily window then has no length on a date
  where neither the seasonal extension nor an exception gives it one. The
  configuration is taken as before.
- The call of `scripts/postprocessing/complete_run.jl` is judged by
  `Supervisor.complete_run_command`, which returns the exit status. The
  arguments, the messages and the statuses of the script are unchanged; the
  three statuses of the function are now under test, the script being one
  call of it.
- `Supervisor.execute_mission!` takes the payload instrument its caller
  built (`payload`), and builds it as before when none is given. An
  instrument on another origin or sampling grid than the plan's, or one
  already advanced, is refused before anything is written.
- The suite tests `ChannelEffects.transfer_completion` on paths it did not
  reach: across the two-day chunks of the window look-up, for a shaped pass
  inside a low-latency period, in the edges of a `sigmoid` pass and in a
  piece that starts inside a `gaussian` pass, each against a closed form or
  a Simpson rule, and for a piece that the quadrature does not resolve
  within its cap on evaluations, where it warns once and returns its
  estimate (sixty overlapping recovery ramps in one hour: the integral
  within 3·10⁻⁷ s, the instants within 0.3 ms; forty ramps reach the cap,
  twenty do not). The cap on the iterations of the root search was not
  reached by any configuration tried and stays untested.
- The benchmark suite times one transfer per pass profile (`transfer`
  group). On a Core Ultra 7 155H under Julia 1.13.5 a transfer of 196 s of
  work two hours into an 8 h pass costs 4 µs (`flat`), 6 µs (`sine`), 11 µs
  (`gaussian`) and 15 µs (`sigmoid`) in the median, and 11 µs when the next
  `sine` pass completes it.

## [3.6.1] - 2026-12-08

Corrections from a review of the changes of 3.4.0 to 3.6.0, and of two
defects of the session figures. On the tick-clock runs of the twelve shipped
scenarios the tables, the batches with their metadata, the PNG figures and
the run records are byte-identical to those of 3.6.0, wall-clock and
provenance entries apart; the PDF figures, which carry their date of
creation, the logs and the copy of the resolved manifest are not compared.
The corrections concern runs with a component failure or a settlement,
inputs that are now refused or read otherwise, and figures of halted
low-latency periods, of long period labels and of windows that hold fewer
than two whole hours.

### Fixed
- `Metrology.discarded_batches` counts the batches of one batch grid at a
  time. A replacement emitter opens its first batch where it resumes, and on
  the tick clock the failure, the restart and the resumption share one
  instant as a rule, so the recorder span was not divided there and one
  count ran across two grids. A run under
  `on_component_failure = "restart"` whose emitter failed inside a recorder
  overflow could show one batch too many: with batches of 10 min, an
  overflow from 07:10, a failure at 07:25 and a halt at 07:45, three where
  the emitter discarded two. The span is now cut at every resumption. A
  halt at the mission epoch after a pre-population that ended in overflow
  showed one batch too few where a batch of the overflow ended at the epoch
  or, with the epoch off the segment grid, between it and the content end of
  the pre-population; an emitter failure at an epoch off the grid did so in
  the second case. The batches that end by the content end of the
  pre-population are now counted, and no batch after them.
  `Metrology.recorder_spans` and the figures drawn from it are unchanged.
- A supervisor whose run directory a settlement closed while the run was
  alive (`Supervisor.complete_run` with `force`, or from where the
  supervisor's process is not seen) no longer writes the tables of an
  interrupted run. Where the settlement had ended before the mission phase
  did, the supervisor post-processed under its `RUN_ABORTED`, so that `Due`
  in `delivery_delay.csv` and the censoring of `alert_latency.csv` ended at
  the last instant of the record, and then removed that sentinel: the
  directory ended with `RUN_COMPLETE` alone, told from an undisturbed one by
  its log and by the tables of the settlement, kept under names ending in
  `#1`. At the end of its mission phase the supervisor now withdraws a
  terminal sentinel it finds, writes `RUN_ACTIVE` again under its own
  record, and reports the settlement in `supervisor.log`. A settlement that
  finds another process's record in `RUN_ACTIVE` when it ends leaves the
  directory to that process. The rows such a settlement added to the hole
  feed remain, its tables remain as `#1` copies, and a consumer that acted
  on the `RUN_ABORTED` while it stood has read a record cut short: such a
  run should be repeated where a consumer follows it. Before it takes a
  directory a settlement reads the sentinels a second time, and refuses a
  directory that is no longer stranded, or in which the supervisor's record
  appeared in `RUN_POSTPROCESSING` since it was found stranded; it has
  written nothing by then. The hand-over is made of file operations without
  a lock, and it returns the sentinels to the supervisor, not what was
  written: it limits the damage of a settlement forced on a run that is
  alive and does not exclude it. Outside it lie a settlement whose taking of
  the directory, or whose end, falls within the same milliseconds as the end
  of the mission phase or of the supervisor's post-processing (on a data
  root shared over a network file system the sentinels are read through the
  attribute cache of the client, and the window grows with its age); one
  still at work when the supervisor has written its tables, whose later
  tables then stand in their place, the supervisor's kept as `#1` copies;
  one begun while the supervisor post-processes, which is not handed back,
  so that both write the products of the run as it ended and `RUN_COMPLETE`
  can stand while either still writes; one that carries an equal owner
  record, made in the supervisor's own process or by a process of another
  container with the same host name and process ID; and one made by 3.6.0
  or earlier, which does not look at the owner when it ends. What the
  supervisor does not write itself, the figures of a run started without
  them, stays that of the settlement.
- A contact-schedule CSV (`contacts.schedule_csv`) is refused, with a
  `[CONFIG]` error, when it holds its header and no rows, when a row has
  more or fewer fields than the header, or when it is not comma-separated.
  A file without rows ran the daily contact window without a message, and a
  duration typed with a decimal comma was read as its integer part under a
  warning of the parser: a run made from either file should be repeated. A
  file separated by semicolons or tabs was refused for the form of its
  instants or, with instants given as dates, accepted by the validation and
  stopped by a `MethodError` when the run snapshot was written; a header
  that named no `Start` column under a quoted comma, a
  doubled quote or a no-break space ended in an error of the parser. A file
  that cannot be opened, or in an encoding the parser cannot take (UTF-16),
  stopped with a `SystemError` or an `ArgumentError` that did not name the
  key, and is refused with the same `[CONFIG]` error. A duration that is no
  number is reported at its row.
- An external series (`physics.external_data_path`) is read by the names of
  its header as the parser reads it: each column is taken at the place of
  its name in the header row, whatever the delimiter and wherever that row
  stands, and padding, a no-break space and surrounding quotes do not count.
  The validation and the reader judge the same header. With the default
  `physics.external_data_columns = []` the reader did not find `Amplitude`
  under a header such as `Time, Amplitude` and took the first column in its
  place, without a message: the payload of the run was the time column. A
  run made from such a file should be repeated. With the column named, the
  validation accepted the file and the reader refused it. A column to be
  read that the header names more than once, padding and quotes apart, is
  refused by the validation and by the reader: of two columns named
  `Amplitude` the first was read, and of `Amplitude ` and `Amplitude` the
  second. A listed column whose name the parser also gives another column
  before it was read from that column, without a message: `Column2` under
  the header `Time,,Column2`, where the parser names the unnamed second
  column so, and `N_1` under `N,N,"""N_1"""` or `N,N, N_1`, where it
  numbers the second `N` so. A run made from such a file should be repeated.
  The validation split the first line on commas: it did not find a column
  named in `physics.external_data_columns` when the file is separated by
  semicolons or tabs, begins with an empty line or ends its lines with a
  carriage return alone, and refused a configuration whose series the reader
  reads. Malformed quoting in the header row is a `[CONFIG]` error of the
  validation. A row of the series with more or fewer fields than its header
  is refused. A decimal comma entered the payload as its integer part under
  a warning of the parser, and a run made from such a file should be
  repeated; a row with fewer fields was read under the same warning where
  the missing cell lay in a column that is not ingested.
- `external_data_rows` in the provenance of a run from an external series is
  the number of rows the reader ingests, as the parser counts them. It was
  the number of lines of the file less one: larger by one for every empty
  line of the file and for every line break inside a quoted cell, and 0 for
  a file whose lines end with a carriage return alone. The `not_generated`
  hole of `masks/gaps.csv` ends at that row, and the run adapter takes it
  for the length of the record, beyond which the payload is zero padding: a
  run made from such a series should be repeated where either is used.
- `physics.sample_rate × physics.segment_duration_sec` of 2⁵¹ samples or
  more, or an infinite product, is refused with a `[CONFIG]` error. The
  product of two decimal inputs lies up to one unit in its last place from
  its integer, and from 2⁵¹ on that unit is half a sample: between 2⁵¹ and
  2⁵² the grid test refused, as not an integer, an integer product that
  Float64 holds half a sample off (70368744177665.1 Hz on segments of 60 s);
  from 2⁵² on it passed any product; and an infinite one ended in an
  `InexactError`. The storage estimate refuses a run of 2⁵³ samples or
  segments or more, where it ended in an `InexactError` from 2⁶³. A contact
  or low-latency duration of 2⁵³ ms or more is refused by its key; durations
  up to 2⁶³ ms were taken, and longer ones ended in an `InexactError`.
- `Supervisor.complete_run` treats a `clock_anchor.toml` that cannot be read
  as absent: a process stopped while writing it leaves it empty or cut
  short, and `TelemetryCore.load_clock_anchor` now throws an `ArgumentError`
  for it. The settlement stopped with a `KeyError` or an error of the
  parser, whatever `force`. A `RUN_ACTIVE` whose process ID no `Int` holds
  names no owner: the settlement stopped on it with an `InexactError`,
  whatever `force`. A write dated more than a second ahead of the caller's
  clock is reported as such, not as written a negative number of seconds
  ago; one dated ahead by less, as file times and the clock of a process
  can differ by a fraction of a second, counts as a write of this moment.
  `scripts/postprocessing/complete_run.jl` refuses an option it does not
  know, and ends with status 2 and a line on the error stream when it left
  the directory to another process.
- The loss labels of the mission figures are placed by the width they are
  drawn at, measured in the face of the theme, against the axis as laid
  out. The width was estimated at half an em a character against an assumed
  share of the figure for the axis. The note of a period label in capitals
  was taken for 58 % of the axis and is drawn over 66 %, so that the loss
  label of a halted low-latency window overlapped it by 29 units. Text in
  lower case was taken for wider than it is ("2 lost this session" for 20 %
  of the axis, drawn over 17 %), so that a count of three digits was set
  across the end-of-run rule beside a gap that would have held it.
- The note of a low-latency period no longer runs under the loss label or
  out of the axis. Where the whole note leaves the loss label no place, the
  label takes the rightmost place that holds it and the period label is cut
  to the room left of it, with an ellipsis; without losses the note is cut
  to the axis. With two lost batches the note reached the loss label from a
  period label of 48 characters in lower case, or of 32 in capitals, on.
- The time axis of a session figure whose window holds fewer than two whole
  hours carries ticks every 30, 20, 15, 10, 5, 2 or 1 min, or as many
  seconds, the coarsest step with three ticks in the window. It carried the
  whole hours alone: one label, or none.

### Changed
- The accuracy of the transfer instants is stated as measured against
  references in extended precision (manual, "Link Capacity and the 24-Hour
  Requirement"). The instant returned is, on the millisecond grid, the exact
  one of a work that differs from the work asked by what the quadrature and
  the root search round: by up to 4·10⁻¹² s for works of up to four hours
  and 1.2·10⁻¹³ s for a minute of work, over 22 starts across an 8 h `sine`
  pass and 400 instants in each of five ranges of the distance from its
  end, from 10 s down to 0.1 s. The error of the instant is half a
  millisecond of the grid and, to first order, that difference over the
  capacity at the instant.
  For a transfer that starts in the pass where it completes the instants lie
  within 1 ms of the exact ones up to 1 s before the end of the pass
  (largest error found 0.64 ms, of which 0.5 ms is the grid); in the last
  second the largest errors found were 1.4 ms down to 0.5 s, 3.2 ms down to
  0.3 s and 20 ms down to 0.1 s. The statement of 3.4.0, 1 ms up to 0.3 s
  before the end, holds for a transfer of a minute of work (largest error
  found 0.46 ms). A transfer carried over whole passes has a larger work
  with a coarser last place: over seven passes the largest errors found
  were 0.9 ms down to 1 s and 2.3 ms down to 0.5 s. The instants do not
  increase with the work at the level of its last place: two works a few
  units apart, whose exact instants lie on both sides of the rounding to
  the millisecond, can complete one millisecond apart in the reverse order
  anywhere in a pass, where 3.4.0 named the last 0.3 s. No instant changes.
- `Metrology.discarded_batches` documents its count for an interrupted run
  as a lower bound except for the batch that completes at an emitter
  failure, which it counts, and the count of a run still being written as
  provisional.
- The main package depends on the standard library `Unicode`.

### Removed
- `PlotTheme.annotation_width`, `PlotTheme.annotation_fraction` and
  `PlotTheme.AXIS_WIDTH_SHARE`, internals of the figure layout that the
  manual listed. `PlotTheme.text_width` and `PlotTheme.annotation_share`
  take their place.

## [3.6.0] - 2026-12-06

On the tick-clock runs of the twelve shipped scenarios four products differ
from those of 3.5.1, all of them session figures: day 0 and day 1 of
`drop_policy` (the loss label moves to the right end of the axis) and day 27
and day 28 of `long_30d_seasonal` ("Recorder capacity" leaves the legend).
Every other product is byte-identical, wall-clock and provenance entries
apart.

### Added
- The mission figures mark the end of a run that their axis runs on past: a
  long-dashed rule on every panel, listed as "End of run". It appears in the
  session figure of a run that ends inside the contact window and in the
  summary of a run shorter than the one-hour floor of its axis. A window
  that the end of the run closes has that rule as its closing edge, and so
  has a disruption whose recovery ends at that instant.
- `RUN_ACTIVE` holds the host name and the process ID of the process that
  holds the run directory, the supervisor or a settlement while it runs, as
  the TOML keys `host` and `pid`. `RUN_POSTPROCESSING` holds the
  supervisor's record once its mission phase has ended, and is empty when a
  settlement places it. A consumer tests the presence of a sentinel, as
  before.
- `Supervisor.complete_run` takes `idle_sec`, the time without a write after
  which a stranded directory counts as abandoned unless a living process of
  this host holds it (60 s by default).

### Fixed
- `Supervisor.complete_run` guards a live run directory by its owner as well
  as by its last write. It took a stranded directory for abandoned when no
  file directly in it or in `plots/` had been written for 60 s, so a
  supervisor that wrote elsewhere for longer (`masks/`, the component
  directories), or that was stopped, could be settled while it ran. The
  settlement's rows then stayed in its hole feed and its tables were
  computed twice; one settled as `RUN_ABORTED` in its mission phase left
  `RUN_COMPLETE` beside that sentinel when it ended. A directory whose
  `RUN_ACTIVE` names a process alive on the same host is now refused,
  however long it has been silent, and the last write is read anywhere under
  the directory, linked directories included; a part of the tree that cannot
  be read stops the settlement. The owner is known only among the processes
  the caller sees: a supervisor in another container or on another machine
  of one data root is guarded by the idle time alone, as before.
  `force = true` skips both tests. When a supervisor and a settlement end
  together, the supervisor's terminal sentinel is the one that stands.
- A heartbeat file that cannot be removed no longer replaces the outcome of
  the mission driver with an `IOError`: it is reported with a warning and
  left, and `run_mission` and `complete_run` remove it when they end.
  Beside a `RUN_POSTPROCESSING` that carries the supervisor's record such a
  file is not read as the mark of a killed driver. A heartbeat file can
  therefore stand beside `RUN_COMPLETE` in a directory of this release; the
  log of the supervisor names it.
- `complete_run` reads the metrics profile up to its last newline when it
  judges the end of the mission phase. In a directory without heartbeat
  files a partial last line made it settle a run at its horizon as
  `RUN_ABORTED`.
- Validation accepts a `sample_rate × segment_duration_sec` that is an
  integer at large products. The test was absolute, 10⁻⁹, below one unit
  in the last place of a product above 2²³ samples per segment, and
  `300000.35 × 100` was refused. The bound is 10⁻⁹ or two units in the last
  place of the product, whichever is larger, and at most a quarter of a
  sample.
- A contact-schedule CSV with a quoted header, a header padded with
  spaces, or a byte-order mark is read. Each was refused, with a message
  about the form of its instants or about a missing column.
- On an ended run the adapter leaves out an unterminated last arrival row
  with an empty `Batch`, with its warning; the row was passed on and failed
  in `RunAdapter.arrival_events`. An empty `Batch` remains a complete field
  in `holes.csv`.
- Session figures with a recorder-full band listed "Recorder capacity", a
  guide only the mission summary draws, and the summary listed it also when
  the level lay outside its buffer axis. The entry stands where the guide
  is visible: in the summary, with the level inside the buffer axis and
  clear of its frame.
- A disruption that begins exactly at the end of the plotted range, or
  whose recovery ends exactly at its start, no longer leaves a dashed rule
  on the frame.
- The label "N lost this session" took the left end of the axis when a
  rule of a later day of the mission lay beyond the window, and could lie
  on a rule at the right end. It is placed as the loss label of the summary
  is: at a free end of the axis or between two rules, and at the right end
  where neither holds it. In a low-latency window the note of the period
  holds the left end, and the label takes the right end or a gap between
  the note and the rules to its right.
- Both loss labels gave way to rules that their figure does not draw: a
  marker or a window declared for after the end of a halted run, a
  low-latency period in the session figure of a regular pass, a disruption
  that only touches the frame. They are placed against the rules drawn on
  their axis, the end-of-run rule among them.

## [3.5.1] - 2026-12-05

On the tick-clock runs of the twelve shipped scenarios every product, the
tables, the batches with their metadata, the PNG figures and the run
records, is byte-identical to that of 3.5.0, wall-clock and provenance
entries apart: the corrections concern stranded runs, figures whose axis
runs on past the end of the record, and the legend entries of shaded
windows.

### Fixed
- `Supervisor.complete_run` settles a stranded run from the heartbeat files
  of its driver. One that is left in the directory belongs to a process
  killed inside the mission phase: the run is settled as `RUN_ABORTED` and
  ends at the last instant of its record (`Metrology.record_end`), whatever
  its profile holds. The rule of the metrics profile, a last row within 1 %
  of the mission span of the horizon, remains for a directory without a
  heartbeat file: a process killed between the end of the mission phase and
  its marker, and the tick runs made before 2.8.0, which wrote no
  heartbeats. Up to 3.5.0 the heartbeat files were not read: a run killed
  within the last 1 % of its mission, up to 7.2 h on a 30-day mission, was
  settled as `RUN_COMPLETE`, its metrology ended at the nominal mission end,
  and the heartbeat files stayed in the directory. `complete_run` removes
  them with `RUN_ACTIVE`, and the driver removes them also when an exception
  ends it (`TelemetryCore.run_ticks!`), so that no settled directory holds
  one.
- The session figures end where the record ends. On a run that ends inside
  a contact window, by a stop, an interruption or a horizon that falls
  inside a pass, the capacity curves, the event layers and the legend end at
  the end of the run. The received counts end with the receiver's record,
  which is earlier on a run that goes on without its receiver
  (`on_component_failure = "continue"`). The axis keeps the span of the
  window, and the minimum width of a shaded band stays that of the axis.
  3.5.0 drew the capacity and the received counts to the end of the window
  in every case, although its notes stated that the session figures draw to
  the end of the run.
- The mission summary of a run shorter than the one-hour floor of its axis
  ends its link-capacity curves, its event layers and their legend entries
  at the end of the run. 3.5.0 drew the capacity, the configured events and
  the markers up to the floor. The guide of the recorder capacity, a level
  and not a series, spans the axis as before.
- The legend of the mission summary and of the session figures lists a
  component outage, a generation gap, a recorder overflow and a low-latency
  period whenever the band is drawn. Windows narrower than the minimum band
  width at the edge of the axis were drawn without their entry, among them
  the failure at which the `abort` policy stops the clock, an outage of zero
  length at the end of the run. A recovery ramp of zero length
  (`recovery_hours = 0`), which is not drawn, is no longer listed.
- Documentation: `Metrology.record_end` exceeds the mission clock by less
  than one segment on a run killed within the first segment of its mission
  phase when the pre-population completed a batch on the segment that
  straddles the epoch; from then on it is the lower bound that 3.5.0 stated
  for every interrupted run. The provenance table of the manual lists
  `schedule_csv_bytes`; the manual and the docstrings of `validate_config`
  and `VirtualInstrument.payload_row` state that a non-integer
  `sample_rate × segment_duration_sec` is refused, where they still said it
  was warned about.

## [3.5.0] - 2026-12-01

On the tick-clock runs of the twelve shipped scenarios the tables, the
batches with their metadata, the PNG session figures and the run records are
byte-identical to those of 3.4.0, wall-clock and provenance entries apart;
the mission summary of each changes, its time axis extended to the end of
the run.

### Added
- `Metrology.receiver_end`, the instant of the receiver's last lifecycle row
  when that row is `down` or `stop`, or `Metrology.run_end` otherwise.
- `Metrology.record_end`, the last instant the record of a run reached.
- The `data_root` keyword of `Supervisor.complete_run`, under which the run
  ID is resolved.
- `TelemetryCore.schedule_csv_path`, the resolution rule of
  `contacts.schedule_csv` (an absolute path, or one that exists relative to
  the working directory, else one under the package root), and
  `Supervisor.embed_schedule_csv!`, which reads the CSV and returns the
  configuration with its passes as `[[contacts.passes]]`, `schedule_csv`
  emptied, and `schedule_csv_path`, `schedule_csv_bytes` and
  `schedule_csv_sha256` under `[provenance]`. The function mutates its
  argument; `mission_plan` copies the configuration first, so its caller's
  dictionary is unchanged.
- The driver entry points are declared `public` and versioned with the file
  contract, beside `RunAdapter`: `TelemetryCore.load_config`,
  `tick_configuration`, `validate_config`, `run_directory`, `DATA_ROOT`;
  `Supervisor.run_mission`, `complete_run`, `figure_backend_loaded`;
  `Sweeps.run_sweep`, `summarize_run`; `Masks.gap_table`; `Export.export_hdf5`,
  `hdf5_available`; `Publication.export_publication_figures`;
  `Metrology.run_end`, `record_end`, `generation_end`, `receiver_end`,
  `discarded_batches`.

### Changed
- The default data root of a copy installed by Pkg, whose package directory
  lies in the `packages` directory of a depot and when
  `DEEPSPACETELEMETRY_DATA` is unset, is `<first depot>/deepspacetelemetry/data`.
  It lies outside the package directory that `Pkg.gc` removes with the
  version, and an installed reader resolves run IDs under the same
  directory. 3.4.0 wrote under the package directory and warned. A checkout
  keeps `data/` of the clone (`headless/data/` for the headless package run
  from a clone); the variable and the `data_root` keyword override the
  default.
- A run with `contacts.schedule_csv` records the passes it read in
  `config_snapshot.toml` as `[[contacts.passes]]` (`start`,
  `duration_hours`, in file order), with `contacts.schedule_csv` emptied, and
  `provenance.schedule_csv_path`, `provenance.schedule_csv_bytes` and
  `provenance.schedule_csv_sha256`.
  Post-processing and readers use the passes of the run, not the file as it
  is later, and `provenance.config_sha256`, hence the run-ID prefix,
  identifies the pass list.

### Fixed
- The mission summary and the session figures draw to the end of the run
  (`Metrology.run_end`). The counters of the metrics profile are held at
  their last values to the end of the receiver's record
  (`Metrology.receiver_end`), open spans close at the end of the run, and an
  open recorder overflow at the end of generation. 3.4.0 ended the axis at
  the last row of the profile, which is change-driven: on a halted run (the
  recorder full from 07:10, stopped at 07:27) it cut 17 min and the whole
  overflow off the figure, and on a complete run it precedes the end of the
  mission by the last quiet interval: on the shipped scenarios at most one
  batch period (10 min, or 2 h for the 2400 s segments), longer wherever the
  counters stay constant, as with a full recorder out of contact or in a
  scheduled generation gap. The profile on disk is unchanged. The figures of
  a run made before 3.4.0 end at the last profile row, and recorder spans of
  zero length are not drawn.
- `Metrology.run_end` ends an interrupted run at `Metrology.record_end`, and
  `generation_end` falls back to `run_end`, so that the count of discarded
  batches, `Due`, the censoring and the figures of a run killed in its
  mission phase stop where its record stops; 3.4.0 took the nominal mission
  end. A run is interrupted when it carries `RUN_ABORTED`, which
  `Supervisor.run_mission` writes when an exception ends the pipeline and
  `Supervisor.complete_run` writes for a mission phase that did not end, or
  when it is still active (`RUN_ACTIVE` without `RUN_POSTPROCESSING`).
  `record_end` is the last instant the record reached, a lower bound of the
  clock: `holes.csv` is left out, since post-processing declares holes at the
  nominal end, and the `RECORDER` rows of `events_tx.csv` count at the end of
  their batch. The count of discarded batches of an interrupted run without
  a `stop` row is the number the record proves, a lower bound; a `stop` row
  of the emitter is a clean end whatever the sentinels say. A pipeline that fails after a
  complete mission phase is taken to end at the last instant of its record,
  at most one quiet interval before the horizon.
  `Supervisor.complete_run` marks an ended mission phase with
  `RUN_POSTPROCESSING` during its post-processing.
- A configuration whose `sample_rate × segment_duration_sec` is not an
  integer (to 10⁻⁹) is refused with a `[CONFIG]` error, a defect fix under
  Design Principle 5 as amended: such a run could not honour the row
  contract. 3.4.0 warned and ran it with rounded segments, so that the row
  tables (`masks/gaps.csv`, `holes.csv`, `label_spans.csv`) and the
  `payload_row` stamps did not match the payload. The comments of the
  configuration files state the bound; every shipped scenario satisfies it.

## [3.4.0] - 2026-12-01

On the tick-clock runs of the ten shipped scenarios with a `flat` profile,
the tables, the batches with their metadata, the PNG figures and the run
records are byte-identical to those of 3.3.2, wall-clock and provenance
entries apart. Those of `backlog_recovery_sine` and
`abstraction_gaussian_peak` differ through the arrival instants: 1427 of
1492 and 921 of 1017 arrival rows move, by 9 and 17 ms in the median, at
most 0.52 and 0.33 s, and the tables, masks and figures derived from them
change.

### Added
- `component_events.csv` has the event `stop`: when the mission clock stops
  before its horizon (the `HALT` sentinel, or the stop flag the `abort`
  policy raises), one row per component that was not down, at the final
  instant of the clock. The file then exists also without a component
  failure. The rows give the end of a stopped run; the metrics profile is
  change-driven, and its last row precedes the stop while the counters stay
  unchanged, as they do while the recorder is full. A run that reaches its
  horizon has none, a process that was killed leaves none, and neither does
  a run whose components are both down.
- `Metrology.run_end`, the instant of the `stop` rows, the later failure
  when both components are down, or the nominal mission end otherwise, and
  `Metrology.generation_end`, the instant of the emitter's last lifecycle
  row when that row is `down` or `stop`, or the mission end otherwise (no
  row, or a last `restart`).
- `ChannelEffects.capacity_integral`, the link capacity integrated between
  two instants, with the constants `QUADRATURE_MAXEVALS`,
  `FILL_TIME_RESOLUTION_SEC`, `FILL_TIME_TOLERANCE_SEC` and
  `FILL_TIME_MAX_ITERATIONS`.
- `TelemetryCore.count_text`, which prints a count that may exceed the
  integer range.

### Changed
- A transfer completes at the instant of the accurate capacity integral.
  `ChannelEffects.transfer_completion` integrates piecewise between window
  edges, disruption breakpoints and, under the daily generator, midnight,
  by adaptive Gauss–Kronrod quadrature (QuadGK) to 10⁻¹⁰ s of work per
  piece, the peak of a `gaussian` and the edges of a `sigmoid` profile
  given to the quadrature as interior points, and solves the completing
  piece by rtsafe, Newton's iteration safeguarded by bisection, to 10⁻⁵ s,
  or to a bracket of 10⁻⁴ s where the capacity vanishes; the instants lie on
  the millisecond grid. An error ε in the work moves an instant by ε/c(τ),
  and near a quadratic zero of the capacity, at the edges of a `sine` pass,
  by (3ε/κ)^{1/3}, with ε the tolerance of the quadrature per piece. On an
  8 h `sine` pass the instants lie within 1 ms of the exact ones up to
  0.3 s before its end, and within a few tens of milliseconds in the last
  0.3 s, where the capacity left in the pass is itself below the tolerance;
  there two transfers whose works differ by less than the tolerance can
  complete in the reverse order. The midpoint rule with 60 s steps of
  3.3.2 completed up to 82 s late in the last two minutes of an 8 h `sine` pass, later for less
  work. A transfer whose exact completion fell within the error of the rule
  before the end of a pass or the onset of a full blackout was carried to
  the next pass or past the blackout, and one that needed slightly more
  than the capacity left before a blackout completed at its onset. A
  transfer costs 3 (flat) to 16 (sine) µs of computation. The effect on the shipped
  scenarios is stated above.
- The emitter tests its stop condition once per clock instant, before the
  segment due there. A `HALT` that appears during its turn takes effect at
  its next wakeup, one segment later.
- QuadGK (MIT) enters the dependencies of the headless package. An existing
  clone runs `Pkg.resolve()` in every environment that takes a package by
  path or holds the headless package (the root, `headless`, `scripts`,
  `docs`, `bench`, `test`, `deploy`, `headless/test`), as CONTRIBUTING
  states.

### Fixed
- On a run stopped before its horizon, and on any run with an emitter
  failure inside a recorder overflow, the count of discarded batches
  (`discarded`, `fraction_within_resolved`), `Due` of `delivery_delay.csv`
  and the Kaplan–Meier censoring of `alert_latency.csv` follow the end of
  the run. `Due` is judged against `Metrology.run_end` and the censoring
  falls there; `recorder_spans` closes an open recorder gap at
  `Metrology.generation_end` and leaves out the emitter outages, from the
  `down` row to the resumption of the replacement; the discarded batches
  are counted in whole batches per piece, the batch completing at a clean
  end of generation not counted and the one completing at a failure
  counted. 3.3.2 counted to the nominal mission end on a halted run and for
  an emitter that stayed down, and counted the outage inside an overflow.
  The gap table and `holes.csv` keep the nominal mission end, as the
  contract states: on a stopped run the `recorder` row of `masks/gaps.csv`
  runs to the nominal end, while `discarded` counts to the end of
  generation. A run without `component_events.csv` gives the products of
  3.3.2. A run of an earlier release post-processed again holds no `stop`
  rows: a halted one is evaluated with the nominal end, as before, while an
  emitter failure inside an overflow, or both components down, enter the
  count, `Due` and the censoring as on a run of 3.4.0, whether or not the
  run reached its horizon.
- On a run whose terminal sentinel stands, the adapter reads a last line
  without newline when it is a complete row of the feed, and a lone line
  when it is the feed's header. A line that is not complete is left out
  with a warning, once per size of the file for a cursor (the whole-file
  forms read with a new cursor at every call), and stays ahead of the
  cursor, so that it is read once the producer completes it;
  post-processing run again by hand on an ended run appends to
  `holes.csv`. A row cut within the decimals of its last instant, or the
  digits of its last count, has the form of a complete one and is read as
  it stands. On an active run nothing changes. `FeedCursor` has a field
  `reported`; the five-argument constructor remains.
- The count of batches needed in flight, the capacity of a pass and the
  daily production are printed through `TelemetryCore.count_text`: a rate
  beyond the integer range (10³⁰ batches/h) validates and runs. 3.3.2
  ended in an `InexactError` in `validate_config` (in-flight count above
  9.2·10¹⁸) or in the mission banner after the run directory existed
  (capacity of a pass above 9.2·10¹⁸). A rate pair that gives a transfer
  time of zero (its ratio underflows), an infinite one (an infinite
  on-board rate) or an infinite rate (a subnormal transfer time) is refused
  with a `[CONFIG]` error, as is a `max_batches_per_hour` below
  3600 / `floatmax(Float64)`, whose transfer time is infinite; the messages
  name the keys. 3.3.2 aborted the first in the receiver and ran the
  others without delivering a batch.
- The component logs honour the `maxlog` of a record, as the console
  logger does: a warning meant to appear once is written once, and the
  keyword is not written (`Supervisor.CleanFileLogger`). No record of the
  pipeline carried `maxlog` before 3.4.0.

### Removed
- `ChannelEffects.linear_fill_time` and the keyword `step_sec` of
  `ChannelEffects.transfer_completion`. Both belong to the implementation,
  outside the versioned surface.

## [3.3.2] - 2026-11-28

On the tick-clock runs of the twelve shipped scenarios, the tables, the
batches with their metadata, the PNG figures and the run records are
byte-identical to those of 3.3.1 under the fixes below, wall-clock and
provenance entries apart.

### Fixed
- A transfer whose work equals the capacity left in a contact window, to
  within floating-point rounding, completes at the end of that window. It
  was deferred to the opening of the next window, with an empty
  transmitting interval there (`ChannelEffects.transfer_completion`,
  `WORK_TOLERANCE_SEC`).
- `alert_latency_markers.csv` gives no latency where the look-back window
  of a marker holds data the on-board recorder discarded, as the
  Kaplan–Meier columns of `alert_latency.csv` treat such a window; it gave
  the completion of the batches that exist.
- For a recorder gap still open at the mission end, `discarded` and
  `fraction_within_resolved` of the delivery compliance count the batches
  finalized before the end. The batch whose content span ends at the
  mission end, which is not generated, and an incomplete one were counted
  as well (`Metrology.discarded_batches`). The count is taken per recorder
  span, in whole batches; 3.3.1 rounded the summed length of the spans,
  which also counted the partial batch of a span closed off the batch grid
  after an emitter restart.
- `RunAdapter.arrival_events(run; after)`, `declared_holes(run; after)` and
  `delivered_rows` leave out a last line still being written, as the feed
  cursors do; they threw on one.
- An infinite value (`inf` is valid TOML) of a key that is converted to an
  instant, a period or a count is refused with a `[CONFIG]` error that
  names the key: the mission span and speed-up, the backlog, the sample
  rate and segment duration, the downlink rate and `max_batches_per_hour`,
  the recorder capacity, the range, the retention grace and log rotation,
  the alert look-back and the delivery requirement, and the timings of
  passes, low-latency periods, disruption events and markers. Each ended in
  an `InexactError`: most before the run, two after the run directory
  existed, the range in the receiver, which aborted the mission with
  nothing delivered, and the two post-processing spans in the metrology
  tables of a finished run. The keys that ran with an infinite value
  (storage budgets, `loss_multiplier`, the on-board data rate, and others)
  are unchanged, as are `low_latency_after_hours` of a marker without a
  low-latency period and `recovery_hours` of a generation event, which are
  not read. An infinite `sigmoid_steepness` is refused under the sigmoid
  profile, where it gave a capacity of NaN. `estimate_artifacts` and
  `check_storage_limits` refuse an infinite value of the keys they read
  when called without the configuration check. A run of 3.3.1 whose
  snapshot holds an infinite post-processing span failed in its metrology;
  post-processing it again stops at the `[CONFIG]` error, before the gap
  table.
- A value that is no array in place of an array of tables
  (`[[disruption.events]]`, `[[events.markers]]`, `[[contacts.passes]]`,
  `[[contacts.exceptions]]`, `[[contacts.low_latency_periods]]`,
  `[[labels]]`) is refused by `validate_config` with a `[CONFIG]` error that
  names the key (`TelemetryCore.checked_table_array`). An empty string was
  read as no entries, a single table gave an error about its first element,
  and a date gave a `MethodError`. A section given a value that is no table,
  such as `[[disruption]]` written for `[[disruption.events]]`, is refused
  the same way; it gave a `MethodError` that named no key, or, for
  `[provenance]` and `[payload]`, passed the check. The conversion to the
  tick clock (`--tick`, the sweeps), which reads `[simulation]` before the
  check, refuses it too (`TelemetryCore.require_section_tables`). The
  accessors read the snapshots of earlier runs as before.
- `scripts/run_sweep.jl --seeds a:step:b` runs the stepped range
  (`Sweeps.parse_seeds`); it ran `a:b`. A `--set` override of a key outside
  the configuration schema is refused; it left every run on the default
  while `sweep.toml` recorded it as applied. An override of an array of
  tables, which a dotted key cannot address, or of `[provenance]`, which the
  pipeline writes, is refused too, as is one of a key the sweep sets for
  every run (`Sweeps.SWEEP_SET_KEYS`: the seed, the four post-processing
  switches a sweep turns off, the publication export), which was recorded
  and overwritten.
- The overlap warning of `validate_config` also catches a link event inside
  a longer one that started earlier, whatever lies between them; it
  compared neighbors in start order only.
- The opt-in installed-copy test carries the headless package in its
  fixture; it had errored since 3.3.0.

### Added
- `validate_config` warns when the in-flight window cannot bridge one
  emitter step, `(max_inflight_batches − 1) ×` transfer time
  `< segment_duration_sec`: the emitter refills the link once per segment,
  and the link then idles between refills with a backlog on board. The
  count it states is a lower bound: a batch that awaits a retry keeps its
  place in the window.
- A run created under the `packages` directory of a depot, the default
  data root of a copy installed by Pkg, draws a `[RUN]` warning: `Pkg.gc`
  deletes it with the package version (`TelemetryCore.inside_depot`).
- The reader package precompiles the read path of `RunAdapter`: its first
  calls in a fresh process take about 1 s, where they took 13 s.
- CI runs the container entry point `deploy/run_mission.jl` on the smoke
  scenario.

### Changed
- The warning for a non-integer `sample_rate × segment_duration_sec` states
  its consequence: the payload rows leave the grid `(r − 1) / sample_rate`,
  and the row intervals of the gap, hole and label tables no longer match
  the segments.
- The worked readers of the Analysis Interfaces page use `RunAdapter`,
  whose names are versioned, in place of `TelemetryCore` functions. The
  physics page states the capacity floor `min_link_factor`, the
  discretization error of the transfer integral and the deferral to the
  next pass of a transfer that the exact integral completes within that
  error of the end of a pass, the cadence of the emitter, and the two
  quantile conventions of the alert-latency table.
- The versioning principle of the Analysis Interfaces page counts as a
  defect fix the refusal of a configuration that an earlier release could
  not run to its end or ran outside the documented types and syntax, and of
  an argument it recorded without applying; the Upgrading and Support page
  lists the refusals of this release.

## [3.3.1] - 2026-11-17

### Fixed
- The alert-latency figure throws an `ArgumentError` when its annotation
  would leave the curves to peak below a quarter of the upper limit
  (`MetrologyFigures.latency_axis_top`), where it held the curve maximum at
  a quarter of the limit and drew the curves into an annotation of fifteen
  lines or more. The annotation has at most four lines; no figure changes.
- The licence check of the headless package reads every entry of a package
  name in the manifest, where it read the first.
- `docs/src/assets/PROVENANCE.toml` records the SHA-256 digest of each
  gallery run's manifest snapshot (`manifest_sha256`) and of the manifest of
  the script environment that renders the animations
  (`[render] scripts_manifest_sha256`).

### Changed
- A correction of a writer's deviation that the contract recorded comes in
  a minor release when it changes what a consumer reads from the runs of the
  shipped scenarios on the tick clock, and in a patch release when it leaves
  them unchanged
  (Design Principles, Upgrading and Support).

## [3.3.0] - 2026-11-16

### Changed
- The receiver times a transfer by the link capacity integrated from its
  start: a transfer lasts until `∫ c(t) dt` reaches the full-capacity
  transfer time (`ChannelEffects.transfer_completion`), so a transfer cut
  by the end of a pass or by a blackout resumes at the next contact. The
  `ingested`, `retry` and `lost` rows of `events_rx.csv` and the `lost`
  holes carry the completion instant of the transfer, where they carried
  its start; a transfer starts when the previous one has completed, without
  credit for an idle interval; its loss multiplier is the largest of the
  disruption events active while it transmits; and a transfer that would complete
  at or after the horizon has no outcome. Contact windows are half-open,
  `[start, stop)`. The two receiver deviations that 3.2.1 recorded are
  gone: delivery delays and alert latencies grow by about one transfer
  time, more where a transfer spans the end of a pass, and `DeclaredAt` of
  `holes.csv` is non-decreasing. `Receiver.ServicePacer` and `serve_slot!`
  are removed.
- The simulator is a package of its own, `DeepSpaceTelemetryHeadless`
  (`headless/`): channel models, instrument, emitter and receiver, masks,
  metrology tables, HDF5 export, supervisor and sweeps, without the figure
  stack. Every package of its dependency closure has a permissive licence
  (MIT, and Apache-2.0 for DataStrings), which its
  test suite checks against `headless/test/licences.toml`. The main package
  re-exports its modules under the same names and adds the figures; its
  products are byte-identical to those of the single package. The HDF5
  export is an extension of the headless package, loaded with `HDF5` (the
  main package loads it); `Export.hdf5_available()` tells whether it is
  there, and a configuration that asks for `hdf5_export` without it stops
  at the configuration check. The three packages share one version.
- `mission_profile.csv` has rows throughout a transfer: the receiver writes
  the profile at every emitter step while a transfer is in flight, where it
  slept through each transfer slot, so a run has more profile rows (about
  75 % more on the stress scenario) and a mask timeline and an animation
  with more frames.
- The metrology figures moved from `Metrology` to `MetrologyFigures`
  (`plot_alert_latency`, `plot_delivery_delay`); the tables stay in
  `Metrology`.
- The alert-latency figure draws the Kaplan–Meier medians and quartiles
  and states the censored counts; the delivery-delay figure states the
  share within the requirement of the batches due or delivered by the run
  end, the batches not yet due, and the batches discarded at the on-board
  recorder.
- `alert_latency.csv` has a row for every look-back at which a live event's
  window lies within the run; where no window completed under both
  doctrines, `N_Alerts` is 0 and the complete-case quantiles are `NaN`.
- The scenarios name their 18-hour outage `solar_particle_event` (label
  "solar particle event"), the safe mode such an event can trigger.

### Added
- `delivery_delay.csv` gains `Due`: whether the content end plus the
  delivery requirement falls at or before the mission end.
  `Metrology.delivery_compliance` gains `due`, `pending`, `discarded` and
  `fraction_within_resolved`, the share within the requirement of the
  batches due or delivered by the run end together with the batches the
  on-board recorder discarded.
- `alert_latency.csv` gains Kaplan–Meier estimates over every live event,
  a window still incomplete at the run end censored there, and a window
  holding data discarded on board or, under the realized doctrine, a batch
  lost for good never complete: `N_Alerts_All`,
  `N_Censored_LIFO`, `N_Censored_FIFO`, and the median and quartiles
  `LIFO_KM_*_Hours` and `FIFO_KM_*_Hours` (`NaN` where not reached). The
  existing columns keep their complete-case definition.
- `Metrology.km_quantile`, `recorder_spans` and `discarded_batches`;
  `Sweeps.summarize_run` gains `pending`, `discarded`,
  `within_requirement_resolved` and the Kaplan–Meier medians at 24 h and
  72 h.
- The environment variable `DEEPSPACETELEMETRY_DATA` names the data root
  (`TelemetryCore.default_data_root`), so a container or a cluster job
  writes its runs to a mounted volume.
- `deploy/`: a Dockerfile and an entry point that run missions with the
  headless package alone, as a non-root user, with the data root at
  `/data`. A run in the image records the git tree of `headless/` as its
  source identity.
- `TelemetryCore.render_figure_product` and
  `Supervisor.figure_backend_loaded`, through which the supervisor reaches
  the figures when the main package is loaded.
- CI runs the headless suite on the compat floor and the current release.
- `reader_tree_sha1` in `[provenance.platform]` and `descriptor.toml`: the
  tree hash of the reader package's directory, which identifies the
  configuration and I/O layer of a run of the headless package in an image.
  The headless package of a clone records the commit
  (`identity_source = "work_tree"`, `git_tree_sha1` = `HEAD:headless`), and
  a directory hash leaves out the untracked manifests.

### Fixed
- `LowLatency` of `delivery_delay.csv` missed an arrival inside a
  low-latency period that overlaps a nominal pass.
- A run without figures no longer announces a plots directory at the end
  of the mission.

## [3.2.1] - 2026-11-16

### Fixed
- A pass that opens on the previous calendar day, when half the seasonal
  extension exceeds `telemetry.session_start`, was missed by the link until
  midnight while the masks and the session figures counted it.
  `TelemetryCore.active_window` and `contact_windows` now include the next
  anchor date. No shipped scenario opens a pass before its own date.
- A marker or label that reads as a number or a boolean (`"1"`, `"007"`,
  `"true"`) made post-processing throw a `MethodError`.
  `TelemetryCore.read_table` reads the text columns of the contract
  (`Batch`, `Event`, `Cause`, `Class`, `Type`, `Label`, `Component`) as
  `String`. A text column without any value now reads as
  `Union{Missing,String}`, and the HDF5 export writes it as empty strings.
- `TelemetryCore.load_segment` reads a payload column as numbers under any
  name; a column of an external file named like a timestamp column of the
  tables (`Marker`, `SimTime`, …) could not be read back.
- `RunAdapter.read_batch_matrix` and `read_batch` throw an `ArgumentError`
  for a batch whose segments do not hold `points_per_batch` samples, where
  they returned a shorter array, and report a batch pruned during the read
  as pruned.
- `RunAdapter.list_batches` no longer lists the backup `<name>#k` of a
  rotated batch directory as a batch with index 0. `batch_rows` and the
  payload reads refuse a name that is not a batch name, `batch_rows` refuses
  a stage other than the four stage directories and reports an absent batch
  as absent.
- The terminal sentinel (`RUN_COMPLETE` or `RUN_ABORTED`) is written before
  `RUN_ACTIVE` is removed; for an instant a run directory carried no
  sentinel and `RunAdapter.open_run` refused it.
- `validate_config` applied its link checks to generation events: a gap
  reaching the mission end was reported as a link blackout, and its overlap
  with a link event as composed capacity. The warning for
  `loss_multiplier < 1` said that it reduces loss; it has no effect, and the
  message says so. A multiplier that is not a number has its own warning.
- `TelemetryCore.run_ticks!` ends with the exception of a failed task when
  no `on_task_failed` callback is given, where it dropped the failure.
- `scripts/launch_dashboard.jl` states how many windows the `[dashboard]`
  flags request; it printed "terminals spawned" also when none was.
  `scripts/postprocessing/complete_run.jl` no longer asks for three threads
  in its usage line.

### Added
- `validate_config` warns when `contacts.seasonal_extension_hours` is
  positive and `contacts.season_peak_day_of_year` is absent: the default is
  day 172, where the shipped scenarios set 89.

### Changed
- The manual states what the code and the sources support. The physics page
  names whole-batch retransmission as an adaptation of CFDP, the FIFO/LIFO
  order as a design choice of the package, and the 18-hour outage of the
  scenarios as a safe mode (a solar flare does not black out an X-band link
  80° from the Sun); it states that the seasonal phase assumes a
  constellation trailing Earth (the Report's baseline reads as leading); it
  cites the Definition Study Report by table and section, and adds the DSN documents, Cobham (1954) and the ESA factsheet.
  Two deviations of the receiver are recorded as known: its outcome rows
  carry the start of a transfer, not its completion, and a transfer that
  follows an idle interval shorter than one transfer time is timed from the
  previous completion. The interfaces page is corrected against the writers
  (reproducibility of wall runs, the heartbeat files, the terminal
  sentinels, presence conditions of the optional files, both worked
  examples). The usage page lists the defaults of the keys it does not
  discuss.
- The README gives the Julia 1.12 route for a project that depends on the
  main package: its Pkg does not follow the `[sources]` of a dependency, so
  both packages are added in one call.
- Configuration comments: the storage budgets are in GiB and MiB (the code
  always used binary multiples); wall-mode-only keys are marked; a batch is
  lost at failure `max_retries + 1`.
- CI: the formatter check is its own workflow on every push and pull
  request with a pinned JuliaFormatter; the floor leg follows `[compat]`
  (`min`); Dependabot watches `reader/`. JET analyses both packages from
  their own files, on the current stable release only, and two
  ExplicitImports owner checks are added.

## [3.2.0] - 2026-11-03

### Added
- `RunAdapter.batch_record(run, name)`: the `BatchRecord` of one batch by
  name, with the record and state rule of `list_batches` (`:ground`,
  `:pruned`, `:lost`), or `nothing` when the batch is in neither `ground/`
  nor `lost/`. It reads the metadata of that batch alone, where
  `list_batches` reads every batch of the run, so a consumer following the
  arrival feed resolves each batch at constant cost and needs no stage
  directory. A string that is not a batch name is an `ArgumentError`.
- The keyword `delivered` of `RunAdapter.read_batch_matrix` and
  `RunAdapter.read_batch`: with `delivered = true`, a batch that is not on
  the ground (lost, pruned or absent) is an `ArgumentError`. The default
  still serves a lost batch from `lost/`.
- `RunAdapter.run_descriptor(run)`: `descriptor.toml` as a
  `Dict{String,Any}`, empty while the file is absent; a schema other than
  `deepspacetelemetry-run/1` (2.5.0 to 2.11.0) and `/2` (3.0.0 and later)
  is an `ArgumentError`.

All three are `public`. A consumer of the adapter now reads nothing from
the run directory by path.

### Changed
- `RunAdapter.list_batches` reads the metadata of each batch once instead
  of twice.

### Fixed
- `TelemetryCore.write_run_descriptor` wrote `descriptor.toml` in place, so
  a reader polling a run during post-processing could find the file empty
  or partly written. It now writes `descriptor.toml.partial` and renames it
  into place after rotating the previous descriptor; a reader finds the
  whole descriptor or none. Contents and file name are unchanged.

## [3.1.2] - 2026-11-02

### Changed
- The manual, the scenario library and the README state where the seasonal
  pass extension acts: it is evaluated on the calendar date of every generated
  pass, so a mission spanning months sees its passes lengthen and shorten with
  the season, and `simulation.start_sim_time` fixes only the phase at which the
  mission enters the cycle. The scenarios dated 1 January 2035 have the term
  disabled; the coverage table says so instead of naming the month. The two
  seasonal scenarios are placed on the cycle: 30 March at the peak, 20 July on
  the declining side. Documentation only; nothing changes at run time.

## [3.1.1] - 2026-11-02

### Fixed
- A run from a copy installed by Pkg was stamped `git_dirty = true`, with the
  warning `[RUN] The package directory … does not match its manifest entry`,
  whenever `TelemetryCore.DATA_ROOT[]` kept its default inside the package
  directory: the identity hash left out the whole data root, while the
  `git-tree-sha1` Pkg records includes the tracked placeholder
  `data/runs/.gitkeep`. The hash now keeps `.gitkeep` placeholders under the
  excluded data root and drops everything else there, so a pristine installed
  copy matches its manifest entry whatever the data root is set to, and run
  and sweep outputs written under it stay out of the hash. Descriptors and
  provenance stamps written by such installs since 2.6.1 carry a true dirty
  flag beside a correct `git_tree_sha1` and `git_commit`.
- The configuration coercions (`checked_number`, `checked_integer`,
  `checked_string`) assert their concrete return types, the supervisor's
  provenance stamp asserts the external payload path a `String`, and the two
  axes of the session figure assert `Axis`: on Julia 1.14, where inference
  widens those calls to `Any`, JET reported seven union-split method errors
  on the paths and axes derived from them. Nothing changes at run time.

## [3.1.0] - 2026-10-31

### Added
- `Masks.hole_feed_excess(run_dir)`: the rows of `holes.csv` the gap table
  does not derive, a hole the table lacks or a repeat of a held one.
  Post-processing reports a non-empty excess as a warning in the run log
  after settling the feed; the table remains the reference and neither file
  is altered. The suite asserts an empty excess on a finished run.

### Changed
- `Masks.write_gap_table` and `Masks.settle_hole_feed!` accept the derived
  table through the `table` keyword; post-processing derives it once for
  the table, the settlement and the check. The products are unchanged.

## [3.0.1] - 2026-10-29

### Changed
- A sweep runs its members concurrently as tasks on the Julia threads
  (`Sweeps.run_sweep(...; workers)`), no longer on worker processes:
  `Distributed` is no longer a dependency, and `scripts/run_sweep.jl
  --workers N` restarts itself once with `--threads=N` when Julia was
  started with fewer. A run shares no mutable state with its siblings, so
  the products are those of the serial sweep; the suite asserts it.
- `TelemetryCore.simulation_settings` reads the `[simulation]` scalars in
  one place for the mission plan, the post-processing plan and
  `validate_config`; `storage_budget` and `retention_settings` enforce their
  own bounds, so an accessor no longer accepts a value the validator
  rejects. The error messages are unchanged.
- A run without a console (`orig_stdout = devnull`, as in a sweep) draws no
  progress bar during the pre-population.
- The suite checks that every shipped scenario validates without an
  unrecognized key.

## [3.0.0] - 2026-10-28

The removals announced in 2.7.0 and 2.11.0. From here on the package is
maintained rather than extended: the manual's Upgrading and Support page
states the policy and lists the changes from 2.x.

### Removed
- The point-wise masks: `post_processing.expand_to_pointwise_masks`,
  `target_event_rows`, `masks/pointwise_mask_*.csv`, the HDF5 group
  `masks/pointwise/`, `Masks.expand_pointwise_mask`,
  `Supervisor.expand_pointwise_masks!`, `Export.write_pointwise_masks!`,
  `TelemetryCore.normalize_target_rows` and `mask_timeline_rows`, the
  estimator term, and the scripts `apply_telemetry_mask.jl` and
  `standalone_mask_expander.jl`. `RunAdapter.delivered_rows` replaces them.
- `RunAdapter.GapTracker`, `declare!` and `open_gaps`, and the derivation of
  holes from the event logs for a run without `holes.csv`.
- `supervision.watchdog_sec` and the `storage.bytes_*` calibration overrides;
  the constants are `TelemetryCore.STORAGE_CALIBRATION`.
- The readers of pre-2.6 producer output: the batch-index rows of a batch
  without a `payload_row` stamp (an error now), the `PayloadRow`-less
  `markers.csv`, the pre-0.10 `Ground_Archive` profile column
  (`TelemetryCore.normalize_profile!`), and the manifest format before Julia
  1.7.
- The 1.0.0 entries of `REMOVED_CONFIG_KEYS` and the `[disaster]` section
  check: such keys are now unrecognized and ignored with a warning.

### Changed
- `RunAdapter.MINIMUM_PRODUCER_VERSION` is 2.6.0, the first producer with
  `holes.csv` and `label_spans.csv`.
- `validate_config` rejects the keys removed here, naming the remedy; the
  accessors still read them from the snapshot of an earlier run, so
  `storage.onboard_capacity_days` of a 2.x snapshot is honoured.
- `descriptor.toml` carries `schema = "deepspacetelemetry-run/2"`.
- `TelemetryCore.supervision_settings` returns `on_component_failure` and
  `max_restarts` only.

## [2.11.0] - 2026-10-28

The last minor release before 3.0: everything 3.0 removes warns here, and
the replacements are in place.

### Added
- `RunAdapter.delivered_rows(run; at)`: the payload rows on the ground at a
  mission instant, the rows of every batch ingested by then (pruned ones
  included) merged into disjoint intervals. The rows come from the
  `payload_row` stamps, so they are exact across generation gaps; on a run
  without gaps the final point-wise mask is 1 exactly on them.
- `telemetry.onboard_capacity_days`, the new place of the recorder size.

### Changed
- The shipped scenarios and `config.toml` take their 3.0 form: no
  point-wise mask keys (their runs no longer write
  `masks/pointwise_mask_final.csv`), no `supervision.watchdog_sec`, and
  `onboard_capacity_days` under `[telemetry]`. Defaults are unchanged; a
  configuration written for 2.10 runs as before.
- Sweeps remove the point-wise mask keys from their member configurations
  instead of setting them to `false`.

### Deprecated
- The point-wise masks: `post_processing.expand_to_pointwise_masks`,
  `target_event_rows`, `masks/pointwise_mask_*.csv` and their HDF5 group,
  `Masks.expand_pointwise_mask`, `scripts/postprocessing/apply_telemetry_mask.jl`
  and `standalone_mask_expander.jl`. They place batch `k` at row
  `(k − 1) · points_per_batch + 1`, which is wrong after the first
  generation gap; use `RunAdapter.delivered_rows`. `validate_config` warns
  when either key is present, and both scripts print a notice.
- `supervision.watchdog_sec`, which has had no effect since 2.8.0.
- `storage.onboard_capacity_days`: still read, with a warning; giving it in
  both `[storage]` and `[telemetry]` is an error.
- Runs of producers before 2.6.0 (no `holes.csv`, no `label_spans.csv`):
  `RunAdapter.open_run` warns, as 3.0 refuses them by default.

## [2.10.0] - 2026-10-28

### Added
- `RunAdapter.FeedCursor(run, :arrivals | :holes)`: a byte-offset cursor
  over `events_rx.csv` or `holes.csv`. `arrival_events(cursor)` and
  `declared_holes(cursor)` return the rows appended since the previous call
  and leave a line still being written for the next one, so following a
  feed costs O(new rows) per poll instead of a re-read of the whole file.
  The `after` forms are unchanged.
- `Supervisor.run_mission(cfg; data_root)` and
  `TelemetryCore.setup_run_dir(run_id; data_root)` place a run under a
  given data root; `TelemetryCore.run_directory(run_id, data_root)`.

### Changed
- The components take their run directory, not a run ID:
  `Emitter.pre_populate(instrument, start, run_dir)`,
  `Emitter.run_emitter(clock, link, run_dir, instrument)` and
  `Receiver.run_receiver(clock, link, run_dir)` require an absolute path
  and reject a bare run ID. `TelemetryCore.DATA_ROOT` is only the default
  of the entry points, and a sweep no longer reassigns it: with
  `workers = 0` it used to stay pointed at the sweep's data root after
  `run_sweep` returned.
- The receiver reads the number of batches on board from the emitter, which
  keeps the count in step with every write to and move out of `onboard/`,
  instead of listing `onboard/` with one `stat` per batch on every loop
  iteration; it lists `link/` once per iteration instead of twice. A
  recorder at capacity holds about two thousand batches, so long and
  saturated missions spend less time in directory scans. Products are
  unchanged.
- The precompile workload runs a short tick mission end to end, figures
  included, in a temporary data root, so the component loops, the event
  writers, the post-processing tables and the figure stage are compiled at
  installation rather than in every run. The first mission of a process
  (the smoke scenario on the tick clock) completes about 24 s sooner
  without figures and about 50 s sooner with them, at the cost of a longer
  precompilation.
- A component log whose rotation or write fails drops the record with a
  line on `stderr` instead of failing the component.
- Internal deduplication without change to any product: the batch
  finalization and the recorder ceiling shared by the pre-population and
  the emitter loop, the loop exit test of both components
  (`TelemetryCore.loop_should_stop`), the receiver's re-attach state,
  retention custodian and status panel as functions of their own, one
  `decorate_axis!` for the event layers of the five time axes, the legend
  rows of the shaded windows as a table, and single definitions of the
  Gilbert–Elliott stationary loss rate and of the payload-column lookup.

## [2.9.0] - 2026-10-26

### Changed
- `TelemetryCore` and `RunAdapter` move into a second package in this
  repository, `DeepSpaceTelemetryReader` under `reader/`, which depends on
  CSV, DataFrames, JSON, TOML, SHA and the standard library only.
  DeepSpaceTelemetry depends on it by path and re-exports both modules, so
  every qualified name (`DeepSpaceTelemetry.TelemetryCore.…`) is unchanged
  and `Pkg.add(url = …)` of the main package still resolves (Pkg collects
  the `[sources]` of a package added by URL). A consumer that only reads
  run directories adds the reader alone, `Pkg.add(url = …, subdir =
  "reader")`, and no longer loads CairoMakie and HDF5. The two packages
  carry one version number. `TelemetryCore.PROJECT_ROOT` is a `Ref` set by
  the host package; `DeepSpaceTelemetry` points it at its own root.

## [2.8.0] - 2026-10-26

### Changed
- One execution model. Wall mode is the tick driver with pacing: before
  releasing a component wakeup at mission instant `t`, the driver sleeps
  until `speed_up` mission seconds per wall second have elapsed since the
  start, for the span `speed_up · mission_wall_seconds`; a host that lags
  releases late and finishes later with the same content. A wall run now
  reproduces the tick run of the same configuration to the byte, and the
  suite asserts it. The components no longer run as threads: one thread
  suffices, and the `--threads=3` advice and the thread advisory are gone.
- Heartbeats in both modes: the driver refreshes `emitter_alive` and
  `receiver_alive` at most once per second, during a pacing sleep as well,
  and removes them when the mission phase ends. `clock_anchor.toml` always
  carries `mode`, `wall_epoch`, `start_sim_time` and `horizon_sim`; a wall
  run adds `speed_up` and the nominal `deadline_wall`. A stranded run counts
  as ended when its last metrics row reaches the horizon (runs made before
  2.8.0 keep the wall-deadline rule).
- The tests of the component loops drive the tick clock directly and assert
  exact counts; the gates that tolerated a slow host are gone.

### Removed
- The wall clock type and its machinery: `SimulationClock`, `due_wall_time`,
  the compile warm-up, the threaded `supervise!` with its heartbeat watchdog
  (`stalled`/`recovered` are no longer written to `component_events.csv`),
  the pacing warnings of `validate_config`, the sleep floor, the lag
  telemetry, the `thread_advisory`, and the `deadline`/`heartbeat_path`
  keywords of `run_emitter` and `run_receiver`. `FileWatching` is no longer
  a dependency.

## [2.7.0] - 2026-10-26

### Changed
- `season_peak_day_of_year` is 89 in every scenario. The former 172 had no
  source in the Definition Study Report; a constellation trailing Earth by
  20 degrees sits about 80 degrees east of the Sun, its geocentric
  declination peaks near day 89, and the daily pass of a northern 35 m
  station (Cebreros) is longest there. The reference scenario
  `recovery_12h_seasonal.toml` (and `config.toml`) starts on 30 March 2035
  instead of 21 June, so its passes are still 12 hours, and its marker
  moves with it; its run is unchanged to the byte, since only the phase
  matters. `long_30d_seasonal.toml` starts on 20 July instead of 1 March,
  its exceptions and markers shifted by the same 141 days, so that its
  passes stay in the 8 to 9 hour range that drives the backlog to the
  recorder ceiling inside the contact gap; its totals change and its
  gallery figures are regenerated.
- The batch-state replay streams: `Masks.replay_batch_states` applies the
  event logs row by row into one state vector per batch, and
  `generate_telemetry_masks` writes `masks/telemetry_mask_timeline.csv` from
  that stream, byte-identical to before, with memory proportional to the
  batch count instead of rows times batches. `reconstruct_batch_states` and
  `batch_states` take `rows` and return records for those rows only; the
  animation requests its frame rows. Within a category the batch
  identifiers are now sorted, which moves a few anti-aliased pixels of the
  animation where markers overlap.
- The row rules of a hole are defined once, `TelemetryCore.batch_hole_rows`
  and `TelemetryCore.gap_hole_rows`, and used by the hole feed, the gap
  table and the run adapter. `RunAdapter.declared_holes` derives the holes
  from the event logs when a run has no `holes.csv` (producers before
  2.6.0), with `declared_at` missing.

### Deprecated
- `RunAdapter.GapTracker`, `declare!` and `open_gaps`: `declared_holes`
  serves both kinds of run; the tracker warns on construction and is
  removed in 3.0.
- The `storage.bytes_*` estimator-calibration overrides: still applied, with
  one `[CONFIG]` warning; removed in 3.0, when `[storage]` keeps
  `max_storage_gb`, `max_file_count`, `max_ram_gb` and
  `onboard_capacity_days`. The configuration files no longer list them.
- The metrology tables `alert_latency.csv`, `alert_latency_markers.csv` and
  `delivery_delay.csv` are written by their own post-processing stage,
  before any figure, whatever the figure flags say
  (`Metrology.write_metrology_tables`). Sweep runs draw no figure at all:
  `Supervisor.run_mission(cfg; figures = false)` skips the figure stages
  and the publication export, as the manual had stated.
- A run directory whose `config_snapshot.toml` is missing or unparsable is
  refused with a `[CONFIG]` error. Post-processing no longer falls back to
  the package's `config.toml`, which re-parametrized the products of a
  damaged run; the HDF5 attribute `config_source` is always `snapshot`.
- `component_events.csv` is written through the package's table writer, so
  its instants carry the documented form.
- Documentation and docstrings: each guarantee stated once and where it
  belongs; corrections against the code and the LISA Definition Study
  Report (catch-up ratio, light time, Kleinrock volume, section numbers,
  the seasonal peak day as a scenario phase); the contract page matches the
  writers (tick runs without heartbeats, the anchor keys, the
  post-processing order, the conditional `masks/batch_epochs.csv`, the
  `STREAM` pair only on a restart); the streaming example runs as a script.

### Fixed
- The suite runs inside one enclosing testset, asserts that no
  post-processing stage logged an error after a mission, derives the JET
  target modules from the package (RunAdapter and Sweeps were missing), and
  runs Aqua's persistent-tasks check on every CI leg but the coverage leg.
  The CI jobs carry timeouts, and the cache action may prune.


## [2.6.2] - 2026-10-14

### Added
- `RunAdapter` declares its names `public` (they are not exported):
  `RunHandle`, `RunGeometry`, `BatchRecord`, `ArrivalEvent`, `Hole`,
  `GapTracker`, `MINIMUM_PRODUCER_VERSION`, `open_run`, `run_geometry`,
  `run_state`, `record_final`, `list_batches`, `batch_rows`, `read_batch`,
  `read_batch_matrix`, `arrival_events`, `markers`, `label_spans`,
  `declare!`, `open_gaps`, `declared_holes`, `row_time`, `time_row`. A
  consumer's qualified access to the adapter now passes ExplicitImports'
  `check_all_qualified_accesses_are_public` without an ignore list. The
  module itself was already public through the package's export list.

## [2.6.1] - 2026-10-14

### Fixed
- A run made from a copy of the package installed by Pkg, the way a
  downstream consumer obtains it (`[sources]` or `Pkg.add(url = …)`),
  recorded an empty `git_commit` in `config_snapshot.toml` and
  `descriptor.toml`: the installed tree has no `.git`. Every run now records
  the identity of its source however the package was installed:
  `git_tree_sha1`, the git tree hash of the source (`HEAD^{tree}` of a
  checkout, the `git-tree-sha1` of the manifest entry of an installed copy,
  or the hash of the directory), never empty; `git_commit` of an installed
  copy from the manifest's `repo-rev` when that is a full commit hash;
  `repo_url` and `repo_rev` of the manifest entry; and `identity_source`
  (`work_tree`, `manifest` or `directory`). `git_dirty` also flags an
  installed copy modified after installation. The interfaces page states
  which fields are authoritative. The publication sidecar records
  `git_tree_sha1` and `git_dirty`, and `sweep.toml` the full identity.
- A package directory inside another git repository, such as an installed
  copy under a version-controlled depot, was given that repository's
  commit. Git is now consulted only for a directory that is itself the top
  level of a work tree.
- `manifest_snapshot.toml` is the manifest that Julia's code loading resolves
  for the active project, including a workspace root's manifest, a
  `manifest` key and `JuliaManifest.toml`; a run in a workspace member's
  environment previously recorded no manifest.

## [2.6.0] - 2026-10-13

### Added
- `label_spans.csv`, written at mission start beside `markers.csv`: every
  labeled interval of the scenario on the payload grid, columns `Class,
  Type, Label, RowFirst, RowLast, ContentStart, ContentEnd` with the row
  convention of the gap table — the `[[labels]]` spans a payload exporter
  declares in payload rows, the blackout and recovery phases of the link
  disruptions, the scheduled generation gaps as configured, the contact
  passes, the low-latency periods, and the initial downtime. Post-processing
  regenerates it only when a run lacks it. Registered in the descriptor
  and the HDF5 export; `RunAdapter.label_spans` reads it.
- The `[[labels]]` configuration section (`label`, `label_start_index`,
  `label_end_index`, inclusive payload rows), validated on load, and the
  free-form `[payload]` section for the provenance a payload exporter
  records, accepted like `[provenance]`.
- `holes.csv`, the declared-hole feed: an append-only table at the run
  root with the columns of the gap table behind `DeclaredAt`, the mission
  instant of the declaration. The receiver appends a lost or pruned batch
  as it declares it, the emitter a scheduled gap when it skips it and a
  recorder gap when the buffer has room again, the supervisor an emitter
  outage before the replacement starts; post-processing settles the feed
  from the gap table, so a finished run's feed and `masks/gaps.csv` hold
  the same holes. A consumer in any language tails one file;
  `RunAdapter.declared_holes` reads it with a cursor and `Hole` carries
  `declared_at`. Registered in the descriptor and the HDF5 export.
- `TelemetryCore.open_recorder_gap_start`, the instant of an open
  recorder gap.
- `physics.external_data_columns`: the columns of the external file to
  ingest, in that order, as one payload under one link accounting — one
  batch, one transfer, one loss draw for every column. Segment files carry
  one column per payload column under its name; the resolved names are
  `external_data_columns` in the provenance and `payload_columns` in the
  descriptor; `RunGeometry.columns`, `read_batch(; column)` and
  `read_batch_matrix` read them. A one-column run is byte-identical to
  2.5.0 (`Amplitude`, or else the first column, written as `Amplitude`).
  The storage estimate scales the payload with the column count.

### Changed
- The instant-to-row conversion of the gap table, the markers, and the
  adapter is single-sourced in `TelemetryCore` (`payload_row_time`,
  `payload_time_row`, `payload_origin`, `mission_epoch`, `mission_end`);
  every result is unchanged.
- The storage estimate counts one declared-hole row per batch.
- `DataSegment` holds a samples × columns `Matrix{Float32}` and the column
  names; the vector form remains as a one-column constructor, and
  `load_segment(...).data` of a one-column file is an n × 1 matrix.

### Fixed
- The `STREAM` gap of an emitter restart opened at the largest `SimTime`
  of `events_tx.csv`, a finalization or transmission instant, which left
  the rows of the failed emitter's partial batch in no batch and no gap.
  It opens at the content end of the last finalized batch, from the
  `payload_row` stamps, or at the payload origin when no batch exists;
  the gap table of a restarted run covers every row no delivered batch
  does, which the suite now asserts.

## [2.5.0] - 2026-10-12

### Added
- `RunAdapter`, the reference consumer shipped with the package: `open_run`
  (by path or identifier, refusing a producer older than 2.1.0 unless told
  otherwise), `run_geometry`, `list_batches`, `read_batch`,
  `arrival_events` with a cursor for tailing, `run_state`, `record_final`,
  and `markers`, all from the file contract; and `GapTracker`, the
  streaming form of the gap table, whose `declare!` turns every `lost` or
  `pruned` row and every closed `gap_start` / `gap_end` pair into a
  declared hole the moment the feeds announce it. On a finished run it
  declares the holes of `masks/gaps.csv` for those causes, which the suite
  asserts.
- `descriptor.toml`, written last among the post-processing products: the
  run's identity for a downstream collection — run, producer version and
  commit, configuration hash, seed, clock mode, payload geometry, the
  external record's hash and length, and the size and SHA-256 of every
  table present.
- `markers.csv` carries `PayloadRow`, the payload row of each marker's
  instant, beside `SimTime` and `Label`.
- `Sweeps` and `scripts/run_sweep.jl`: ensembles and parameter sweeps on
  the tick clock, one run per seed with overrides of any key, serial or
  over worker processes, the post-processing reduced to tables, and the
  realized totals of every run in `data/sweeps/<PREFIX>/summary.csv` with
  the sweep's provenance in `sweep.toml`.

### Changed
- The package depends on the `Distributed` standard library for the
  worker processes of a sweep.

## [2.4.0] - 2026-10-12

### Added
- `simulation.mode = "tick"`: the mission runs on a logical clock
  (`TelemetryCore.TickClock`) that advances from one component wakeup to
  the next, with the emitter and the receiver as cooperative tasks of one
  thread under a driver, so nothing is paced against the host and the
  same configuration and seed reproduce the event logs, the mask timeline,
  the batch epochs, and the metrics profile (apart from its wall-clock
  column) to the byte on one platform. The span is `mission_days`;
  `speed_up` and `mission_wall_seconds` are rejected in that mode, as is
  the console status panel, and the dashboard launcher refuses it. At an
  equal instant the emitter runs before the receiver; the receiver's idle
  and retransmission waits are cut short by the emitter's activity; a
  segment whose content interval ends at the horizon is not generated.
  `clock_anchor.toml` carries `mode` and, for a tick run, `horizon_sim` in
  place of the wall deadline. The wall mode is unchanged: its waits go
  through the same clock interface (`TelemetryCore.wait_until!`) and its
  behaviour is the one the suite and the scenario runs had before.
- `scenarios/deterministic_1d.toml`, one mission day on the tick clock,
  the smoke scenario's physics over a full day; the suite runs it twice
  and asserts the reproducibility, and asserts the production count from
  the span alone.
- `--tick` on `scripts/run_full_sim.jl` runs any configuration on the
  tick clock with its span unchanged (`TelemetryCore.tick_configuration`
  in a session: `mission_days` from the wall span, the wall keys removed,
  the status panel off). The gallery of the manual (`docs/render_assets.jl`)
  runs every scenario that way, so its figures and realized totals are
  reproducible to the byte from the scenario, the seed, and the commit
  recorded with them; the provenance file and the gallery page say so in
  place of the one-realization hedge.
- `masks/gaps.csv`, the gap table: every hole of the delivered record as a
  payload-row interval with its cause — a lost or pruned batch, a batch
  undelivered at run end, a generation gap by type (`stream`,
  `scheduled`, `recorder`), or the unreached tail of an external record —
  with the batch and the content interval, sorted by row; the rows of the
  table and the rows no delivered batch covers are the same set, which the
  suite asserts on a lossy tick run and on a run with a scheduled gap.
  Written first among the post-processing products, exported to
  `products.h5` as `masks/gaps`, computable for older runs by
  `Masks.gap_table`. The Analysis Interfaces chapter makes it the input of
  the stationary reader.

### Changed
- The manual's Analysis Interfaces chapter is organized around the two
  consumer classes a run serves. A streaming consumer follows an active run:
  attach on the sentinels and the snapshot, tail the arrival feed, keep the
  coverage, tell a pending hole from a permanent one through the
  transmission log, leave at the terminal sentinel. A stationary consumer
  opens a finished run: the delivered series on the payload grid with every
  hole declared and its cause stated (lost, pruned, generation gap by type,
  undelivered or not generated by run end, beyond the record), the arrival
  stream replayed, and the prepared products. Each class has a worked
  reader in Julia, checked against recorded runs, and describes the
  consumer archetypes a downstream analysis is built from: a run adapter
  answering five questions, a streaming engine, a detector, an online
  estimator, a replay engine, a batch inference, a gap-aware statistic.

### Fixed
- The requirement label of the delivery-delay figure keeps clear of a
  curve that ends beside its rule. The label was placed against the curves
  crossing the rule only, so a live family delivered in full shortly before
  the requirement ran up to the label's edge. The curves are now evaluated
  across the label's footprint on either side of the rule, and the label
  stands on the right of the rule when the left holds no free slot. The
  curves themselves step up at each delay rather than one delay early:
  they were drawn with the plotting library's default step, which holds
  each value up to its abscissa instead of from it.
- The suite checks the downlink during a scheduled generation gap against
  the signature of the defect fixed in 2.1.1 (no transfer placed on the
  link, at most the in-flight batches delivered) instead of against the
  rate a host reaches. A shared Windows runner delivered four batches in
  the gap where the test demanded five, without a defect in the emitter.

## [2.3.1] - 2026-10-05

### Changed
- The mission summary of a mission longer than 120 days draws the capacity
  as its mean over each mission day. Drawn pass by pass, a year of daily
  passes filled the panel as a solid block; the daily mean shows the
  seasonal extension, the missed passes, and the disruptions as levels.

- The package runs on CSV.jl 1.1 and JSON.jl 1 in place of CSV.jl 0.10 and
  JSON3, which cannot be installed together with CSV.jl 1.x. CSV.jl 1.x
  infers instants and text as types of its own and writes a `DateTime`
  without the decimal the tables have always carried, so every table is now
  read with stated column types (`TelemetryCore.read_table`) and written
  with a stated timestamp form (`TelemetryCore.write_table`). The tables
  are unchanged to the byte; in `metadata.json` the keys appear in a
  different order.

### Fixed
- Count axes that reach 10⁴ (received batches, buffer, lost batches, batch
  identifiers of the raster and of the animation) carry tick labels with one
  common power of ten in the form `10⁴`, `2×10⁴`; they read `1×10⁴` before.
- `bench/benchmarks.jl` benchmarks the event-log replay through
  `Masks.batch_states`. It still named the function at its place before
  2.0.0 and stopped there.

## [2.3.0] - 2026-10-05

### Added
- `post_processing.session_figures` switches the per-contact session
  figures off and `post_processing.session_figures_max` caps them at that
  many windows, evenly spaced over the mission (0, the default, is no cap).
  Both are read from the run's snapshot, so the publication export selects
  the same windows.
- The sentinel `RUN_POSTPROCESSING` stands beside `RUN_ACTIVE` from the stop
  of the emitter and the receiver to the end of the lifecycle: payload,
  event logs, and metrics are final while it is present.
- `scripts/postprocessing/complete_run.jl` (`Supervisor.complete_run`)
  completes a run whose supervisor process was killed during
  post-processing: the products are recomputed from the data on disk and
  the stranded `RUN_ACTIVE` is settled as `RUN_COMPLETE`, or as
  `RUN_ABORTED` when the mission itself was cut short.
- The start-up estimate prints the RAM of the figure stage (`Figure RAM`)
  and checks it against `storage.max_ram_gb`.

### Changed
- The post-processing writes the alert-latency and delivery-delay tables
  first, then the mask timeline and the raster, then the mission summary and
  the session figures. The cheap products no longer depend on the long
  stage completing.

### Fixed
- The figure stage holds one figure in memory. Every figure of a run was
  drawn inside one theme scope, which kept all of them reachable until its
  end, about 75 MiB per session figure: a 365-day mission reached 13.7 GiB
  after 163 session figures and was killed by the kernel, which left
  `RUN_ACTIVE` behind and the metrology tables unwritten. Each figure now
  has a scope of its own and is released after saving; a 360-day profile
  renders at a constant resident size.
- The suite asserts the closing of the recorder-overflow gap only when the
  overflow began before the contact opened. On a host that stalls through
  the first half second of that test the batches go straight to the link,
  its in-flight slots fill, and the gap cannot close; the assertion then
  failed on shared CI runners without a defect in the emitter.

## [2.2.0] - 2026-10-05

### Added
- `masks/batch_epochs.csv` carries a `PayloadRow` column, the payload row of
  each batch's first sample from its metadata (missing for batches written
  before 2.1.0), so point-wise mask rows re-anchor on the payload without
  reading every batch directory; the HDF5 export's `masks/batch_epochs`
  group gains the same dataset.
- The manual has a Scenario Gallery chapter: ten of the shipped scenarios
  through the figures of one run each, with the realized totals tabulated
  from the provenance record, and `scenarios/README.md` shows the mission
  summary of each. `docs/render_assets.jl` runs the scenarios, reduces the
  figures, and writes `docs/src/assets/PROVENANCE.toml` with the commit, the
  platform, and the totals of every run and the digest of every file.

### Changed
- The figures of the README and of the manual come from runs of the current
  code and live under `docs/src/assets/gallery/`. The totals quoted for the
  stress scenario and the regimes stated for the stress and the recovery
  scenario (scenario library, usage page) are those the receiver reaches
  since its slot deadlines were chained in 2.0.1: about 210 batches per
  12-hour pass, a buffer near 540 batches at the end of the stress week.

### Fixed
- The filled areas of the received-batch panels follow their staircase
  edges. The fill interpolated linearly between metrics rows while the edge
  was drawn as a step, so a low-throughput session (a recovery ramp, a
  low-latency period) showed a sloped fill crossing its own outline.
- The capacity curves of the mission summary are evaluated from the link
  model on a uniform grid, as the session figures already do, instead of
  joining the metrics rows. The rows are written on change only, so an
  interval without one — the start-up before the first pass, a contact gap
  with the recorder full — was bridged by a sloped segment the capacity
  never followed.
- The Lost strip of the mission summary shades generation gaps and
  recorder-full intervals like the panels above it, and its count
  annotation moves to the widest interval free of event edges when both
  ends of the strip carry one.
- The capacity panels draw one grid, that of the capacity axis. The buffer
  axis on the right added its own, at a spacing unrelated to the first.
- The loss marks of the mission summary and of the session figures are
  drawn without a stroke. Under a drop policy they come by the dozen per
  pass, and the stroked marks merged into a dark band that hid the loss
  color.
- The batch-routing animation keeps the newest batches inside the frame. On
  a decimated profile the sliding window trailed the leading edge of the
  queue, whose markers ran past the right-hand limit. The right margin holds
  the half of a tick label that falls on that limit, and the legend names
  the lost batches *Lost*, as the static figures do.

## [2.1.2] - 2026-10-05

### Changed
- The manual and README figures are re-rendered with the plotting code of
  2.2.0 from a new run of `scenarios/stress_8h_bursty.toml` on 2.1.1. Code and behavior are those of 2.1.1.

### Fixed
- The regimes stated for the stress and the recovery scenario (usage page,
  scenario library) follow the receiver pacing in force since 2.0.1.

## [2.1.1] - 2026-09-30

### Fixed
- The downlink keeps serving the on-board buffer during a scheduled
  generation gap. Up to 2.1.0 the emitter placed no batch on the link from
  the gap start until the first segment after the gap was due: only the
  batches already in flight (at most `telemetry.max_inflight_batches`)
  drained, so with the link up a gap left the downlink idle for most of its
  duration and delayed the backlog by about as much. The loop now wakes at
  every segment boundary while nothing is generated and refills the free
  in-flight slots. Runs with a `SCHEDULED` gap during a contact see earlier
  deliveries (`events_tx.csv` `tx`, `events_rx.csv` `ingested`) and the
  derived delivery-delay and alert-latency products; payloads, content
  epochs, and gap rows are unchanged.

## [2.1.0] - 2026-09-30

### Added
- Every batch's `metadata.json` carries `payload_row`, the payload row of
  its first sample: row `r` is the sample at
  `payload_origin + (r − 1) / sample_rate`, in external mode data row `r` of
  the input CSV.
- `config_snapshot.toml` records `payload_origin` at `[provenance]` in every
  run: the content instant of payload row 1, `start_sim_time` less
  `initial_downtime_days`, as an ISO-8601 string. External runs keep
  `external_data_rows` and `external_data_sha256` beside it.

### Changed
- For contributors: `VirtualInstrument.InstrumentState` carries the payload
  origin, `segment_samples!` became the stateless `segment_samples` with a
  row address, `segment_id`, `payload_row`, `advance_to!`, and `resumed` are
  new, and `Supervisor.record_generation_gap!` takes the resumption instant.
  A restarted emitter reuses the loaded external series instead of reading
  the file again.

### Fixed
- An external payload stays aligned with the content epoch through scheduled
  generation gaps and emitter restarts. Up to 2.0.1 the series was read
  sequentially, independently of the content clock. After a scheduled gap
  (`events_tx.csv` rows with Batch = `SCHEDULED`, in the blind spot or the
  mission phase) the content epoch jumped to the gap end while the series
  resumed where it had stopped, so every later batch carried rows from
  before its `content_epoch`: each gap added its span from the end of the
  last segment generated before it (1432 rows, 1.99 h, for a two-hour
  repointing at 0.2 Hz). A restarted emitter (`component_events.csv`: Component
  `emitter`, Event `restart`) read the series again from row 1, stamped
  with the current mission time. Runs with `physics.data_source =
  "external"` whose `[provenance.platform] package_version` is 2.0.1 or
  earlier are affected from the first `SCHEDULED` `gap_start` or the first
  emitter restart on; earlier batches and runs with neither, recorder
  overflows (`RECORDER`) included, are correct. The payload is now
  addressed by time: a segment opening at `e` starts at payload row
  `(e − payload_origin) · sample_rate + 1`.
- Segment identifiers are positions on the payload grid,
  `(e − payload_origin) / segment_duration_sec + 1`, and never repeat within
  a run. Up to 2.0.1 a restarted emitter numbered its segments from 1
  again, in either payload mode, so `seg_<id>.csv` names repeated.
- After a scheduled gap or an emitter restart, generation resumes at the
  first segment boundary of the payload grid at or after the scheduled end
  or the restart instant, and the `gap_end` row (`SCHEDULED` or `STREAM`)
  records that instant; `[gap_start, gap_end)` of a scheduled gap is exactly
  the content not recorded. Up to 2.0.1 generation resumed at the instant
  itself, which moved every later segment off the grid and, when the
  instant was off the sample grid, placed the samples between rows. In
  synthetic runs this moves post-gap content epochs by less than one
  segment period. Runs without a scheduled gap or an emitter restart are
  unchanged apart from the added fields.
- The analysis-interfaces page stated the mapping of batch `k` to rows
  `[(k − 1) · points_per_batch + 1, k · points_per_batch]` as row-exact for
  every external run; it holds only without generation gaps of any kind,
  and `payload_row` is the reference otherwise.

## [2.0.2] - 2026-10-05

### Changed
- The manual and README figures are re-rendered with the plotting code of
  2.2.0 from a new run of `scenarios/stress_8h_bursty.toml` on 2.0.1. Code and behavior are those of 2.0.1.

### Fixed
- The regimes stated for the stress and the recovery scenario (usage page,
  scenario library) follow the receiver pacing in force since 2.0.1.

## [2.0.1] - 2026-09-30

### Changed
- Documentation names the payload as what it is since 2.0.0 — a binary flag
  series — and the TOML comments call `sample_rate` the payload sampling
  frequency; the README's full tree lists `Receiver.jl`, the twelve API
  pages, the `[supervision]` section, and the complete run-directory
  contents; the Documenter build checks `Masks` and `MissionFigures` for
  missing docstrings.
- Compat bounds of the non-upgradable standard libraries are `"1"` in every
  environment: they follow the Julia version, and the former `"1.11"` bounds
  invited a bump per Julia release.
- Author metadata carries the name only (`Project.toml`, `CITATION.cff`, the
  manual).
- `.gitignore` covers the whole `data/` tree except `data/runs/.gitkeep`, a
  root `plots/` directory, and coverage outputs.
- The physics page sources the mission epoch of the shipped scenarios in
  the LISA science ground segment conventions (Baghi et al. 2026,
  arXiv:2603.22377) and lists every reference with its DOI.
- Docstrings cite the Definition Study Report with its DOI; the manual,
  the README, and the docstrings use American spelling throughout
  (backward, afterward, acknowledgment).

### Fixed
- Shaded event spans narrower than 0.6 % of the plotted range are widened
  about their center to that width: a 15-minute repointing gap on a
  seven-day mission summary had collapsed to a line, losing the band its
  legend entry shows.
- The batch-tracker animation and the showcase routing frames draw their
  markers without a stroke: with hundreds of batches in a row the default
  black strokes merged into a black bar and hid the family colors.
- The receiver paces its download slots against a running wall-clock
  deadline: a slot starts when the previous one completed, so the loop's own
  work — directory scans, the metrics row, the file moves — is absorbed into
  the slot instead of being added to every one of them. Before, the realized
  slot ran about 6 % long (a median 208.8 s between ingestions against the
  195.7 s the physical link implies), so the nominal scenario left a residual
  buffer growing by about six batches per pass on an idle host; with the fix
  the median is 194 s and the buffer clears at the end of each pass. A
  deadline still in the past after chaining means the host cannot keep the
  modeled rate, and the loop yields instead of sleeping.

## [2.0.0] - 2026-09-24

### Changed
- **Breaking:** the synthetic payload is a binary flag series — `0` on a
  segment holding noise only, `1` on a segment whose content span holds an
  event marker — instead of amplitude-calibrated LISA noise. It is declared
  by `[[events.markers]]` and involves no random draw. `seg_*.csv` keeps its
  `Amplitude` column; a physical noise or waveform model enters through
  `physics.data_source = "external"`.
- **Breaking:** `simulation.rng_seed` seeds the packet-loss channel only, and
  directly, so the loss realization of a given seed differs from 1.x.
- **Breaking:** an unknown `telemetry.bandwidth_profile` is a `[CONFIG]`
  error; it was a warning and ran as `"sine"`. `VisibilityModel` rejects an
  unknown profile at construction.
- **Breaking:** `post_processing.publication.column_width_mm` must lie in
  [100, 400]; the floor was 40.
- **Breaking:** the run identifier is
  `RUN_cfg=<8 hex>_pid=<pid>_t=<yyyymmdd_HHMMSS>`: it opens with the first
  eight hex digits of `TelemetryCore.config_sha256`, the SHA-256 of the
  configuration as sorted TOML without its provenance section, which the
  snapshot also records at `provenance.config_sha256`.
  `TelemetryCore.generate_run_id` takes the configuration.
- **Breaking:** `Emitter.pre_populate` and `Emitter.run_emitter` take the
  payload instrument as an argument — `pre_populate(instrument,
  start_sim_time, run_id; batch_size, …)` and `run_emitter(clock, link,
  run_id, instrument; batch_size, …)`. The keywords `sample_rate`,
  `segment_duration_sec`, `data_source`, `ext_path`, `initial_downtime_days`,
  and `instrument`, with their defaults, are gone; `batch_size` is required.
  The supervisor builds the instrument from `[physics]` once
  (`Supervisor.build_instrument`, anchored by `Emitter.instrument_epoch`),
  and a restarted emitter's fresh instrument in the same place.
- The batch-state timeline is read through `TelemetryCore.read_mask_timeline`
  (one task) by the raster, the point-wise expansion, and the HDF5 export;
  the supervisor counts its rows with `TelemetryCore.mask_timeline_rows`, a
  line count, instead of parsing the wide table.
- **Breaking:** `Receiver` is the ground-station loop only. The figure
  products moved to `MissionFigures` (mission summary, session figures,
  batch-state raster, the shading and legend helpers) and the batch-state
  products to `Masks` (`batch_states`, `generate_telemetry_masks`,
  `expand_pointwise_mask`); every `Receiver.<name>` of those families is
  now `MissionFigures.<name>` or `Masks.<name>`. The receiver loop no longer
  renders the mission figures at exit: `Supervisor.post_process!` renders
  them as its first stage, and a standalone `run_receiver` leaves `plots/`
  to `MissionFigures.generate_mission_plots`.
- The storage estimate sizes a PNG figure at 1.2 MB, the measured maximum of
  the standard-layout export (4800 px wide) plus a margin, instead of 2 MB.
- The test suite is split by subject into `test/<subject>.jl` files included
  from `runtests.jl`, with the shared helpers in `test/helpers.jl`; the
  publication-export testset is two testsets, the standard-layout helpers
  and the export itself.
- `Receiver.shade_outages!` is `MissionFigures.shade_spans!`, the generic span
  wash; the low-latency period's edges are dash-dot-dot, distinct from the
  dotted nominal-capacity curve; `MissionFigures.marker_times` (formerly
  `Receiver.marker_times`) reads the markers through `TelemetryCore.load_markers`.
- Every figure is composed at one standard layout — 1200 Makie units wide,
  26-unit type, 3-unit data lines, fixed panel heights — and a publication
  export scales it as a whole, so a narrower figure is a miniature of the
  standard one. Figure heights and legend rows follow from Makie's own layout
  measurements. The figures of 1.x were composed at 673 units with 12-unit
  type, and shrank type and strokes non-linearly below the design width.
- The figure legends group their entries under the headers `Link`,
  `Received`, and `Events`.
- The batch-state raster draws delivered batches in the live or the archive
  color of the other figures, according to the batch family, lists only the
  states present, and labels mission time in days.
- Mission-time axes shorter than two days carry hours instead of a single
  `Day 0` label.
- `physics.segment_duration_sec` must be a whole number of milliseconds, and
  sub-second segments now advance the content clock exactly (it advanced by
  whole seconds). A segment must hold at least one sample (was two).
- Manifests are no longer tracked. `Project.toml` with `[compat]` defines
  each environment, and every run stores the manifest it was resolved on as
  `manifest_snapshot.toml`.
- Every script includes its environment's `activate.jl` as its first
  statement; `--project` is never needed.
- `scenarios/long_segments_confusion_band.toml` is renamed
  `scenarios/long_segments_2400s.toml`.
- The storage estimate sizes a synthetic payload by
  `bytes_per_flag_sample` and an external one by `bytes_per_sample`.
- CI runs the suite on three threads, serializes documentation deployments
  across `main` and tags, and cancels superseded runs on pull requests only.

### Added
- `git_dirty` and `versioninfo` under `[provenance.platform]` of
  `config_snapshot.toml`, and `manifest_snapshot.toml` in every run
  directory.
- Storage calibration key `bytes_per_flag_sample`.
- A `[CONFIG]` warning when `post_processing.state_raster` is enabled while
  `generate_mask_timeline` is disabled: the raster is drawn from the mask
  timeline and is skipped.
- Dependabot updates for the `julia` ecosystem, weekly, grouped into one pull
  request per environment; CSV major updates are ignored until the 2.1
  migration to explicit column types.
- A "How to cite" section with a BibTeX entry in the README.
- A versioning policy: the public surface is the run-directory contract,
  the configuration schema, and the entry-point scripts (README, manual,
  CONTRIBUTING); the Julia modules and functions are the implementation
  and may change between minor releases.
- `<run_dir>/supervisor.log`: the `[SUPERVISOR]`, `[POST]`, and `[CONFIG]`
  records of the mission and its post-processing, teed with the console. A
  detached run's records reached no file.

### Removed
- **Breaking:** the noise model and its API: `lisa_noise_psd`,
  `lisa_instrument_psd`, `lisa_confusion_psd`, `welch_psd`,
  `synth_windowed_block`, `synth_windowed_block!`, `CONFUSION_FITS` and the
  other model constants of `VirtualInstrument`, `TelemetryCore.L_ARM`,
  `TelemetryCore.F_STAR`, `Metrology.payload_series`,
  `Metrology.plot_payload_spectrum`, `Supervisor.RESTART_SEED_OFFSET`, the
  `rng` keywords of the instrument and the emitter, and the
  `payload_spectrum` figure.
- **Breaking:** the keys `physics.confusion_observation_years`,
  `physics.noise_f_min_hz`, and `post_processing.payload_spectrum`. A
  configuration that carries one is rejected with the remedy named; the
  snapshot of an older run still reads.
- The narrow-width layout machinery of 1.2.0: the short label forms
  (`PlotTheme.label`), `PlotTheme.label_extent`,
  `PlotTheme.annotation_width_fraction`, `PlotTheme.legend_row_height`,
  `PlotTheme.FIG_SIZE_SUMMARY`, `PlotTheme.FIG_SIZE_SESSION`,
  `Receiver.legend_banks`, `Receiver.summary_figure_height`,
  `Receiver.LEGEND_COLGAP`, `Receiver.AXIS_MARGIN_UNITS`,
  `Receiver.LOST_STRIP_SHARE`, and `Metrology.ANNOTATION_BLOCK_TOP`.
- Dependencies `FFTW` and `AbstractFFTs`.
- The CompatHelper and TagBot workflows; the package is not registered.
- The `Pkg.add` by URL install from the README and the manual; the package
  is used from a clone of the repository, and every run is written under the
  clone's `data/runs/`.

### Fixed
- The PDF twin of the batch-state raster drew one vector rectangle per cell,
  over 10 MB for a week-long run against the 100 kB the storage estimate
  allows a vector figure. The raster is now embedded as an image.
- The link-state label of the batch-routing animation compared a percentage
  against a fraction and ignored `telemetry.min_link_factor`, so a link below
  the transfer floor read as a contact pass.
- The storage estimate's file count omitted the figure products added in
  1.2.0.
- A `retention.log_rotate_mb` giving a non-integer byte count raised an
  `InexactError` after the run directory had been created.
- The caption on the manual's landing page quoted superseded run totals.
- A batch-state raster requested without a mask timeline was skipped without
  a message.
- The alert-latency annotation read "1 live events".
- The vertical label of the delivery-delay requirement rule started above
  the corner annotation regardless of the curves and crossed the all-batches
  curve; it now takes the free end of the rule.
- On the stacked figures, a tick label at the top of the lower panel met the
  zero of the panel above across the row gap (a session y-limit of 30 or 150
  batches); the lower panel prunes the tick within 5 % of its upper limit.
- The session figure's loss count shared its row with the lost-batch pins;
  the pins sit lower.
- The lost strip's tick step was a third of the range rounded up (0, 36, 72,
  108); it is a 1–2–5 step, and the lost percentage carries three
  significant digits.
- A recorder toggling at capacity on a weak link opens a gap per transmitted
  batch, and at mission scale the boundary lines of those gaps tiled the
  panels; gaps closer than 0.5 % of the plotted range are drawn as one band.
- A zero realized alert latency drew on the axis frame; the alert-latency
  axis keeps a margin below zero.
- The pre-population progress bar wrote carriage-return frames into the log
  of a detached run; it is drawn only when the standard error stream is a
  terminal.
- The HDF5 export stamped the project `config.toml` as a run's configuration
  snapshot when the run had none, silently. The root attribute
  `config_source` says `snapshot` or `fallback`, and a missing snapshot is
  reported like a corrupt one.

## [1.2.2] - 2026-10-05

### Changed
- The manual and README figures are re-rendered with the plotting code of
  2.2.0 from the recorded run of 1.2.1. Code and behavior are those of 1.2.0.

## [1.2.1] - 2026-09-30

### Changed
- The manual and the docstrings follow the writing conventions of 2.0.1:
  literature references carry their DOIs, the LISA conventions document is
  cited in its published issue (Baghi et al. 2026, arXiv:2603.22377),
  American spelling throughout, commands without `--project=.`, and author
  metadata with the name only. Code and behavior are those of 1.2.0.
- The manual and README figures are re-rendered with the plotting code of
  2.0.1 from a new run of `scenarios/stress_8h_bursty.toml` on 1.2.1.

### Fixed
- Robson, Cornish & Liu (2019) is cited by the paper's equation numbers:
  Eq. 13 for the instrument term, Eqs. 10 and 11 for `P_OMS` and `P_acc`
  (Eq. 1 before).

## [1.2.0] - 2026-09-13

### Added
- An `activate.jl` in every environment — the package, `test/`, `docs/`,
  `bench/`, `scripts/` — so `julia -i test/activate.jl` opens a REPL in that
  environment.
- Two run products behind their own `[post_processing]` flags, both in the
  publication export: `state_raster.png`, the batch-state timeline as a
  raster (one column per batch, one row per recorded event, the LIFO
  backfill visible as the higher identifiers turning first), and
  `payload_spectrum.png`, the delivered payload's spectrum against the
  analytic model it was drawn from.
- The README and the manual's landing page show the mission summary and the
  batch-routing animation of `scenarios/stress_8h_bursty.toml`;
  `PROVENANCE.toml` beside them records the run and the commit, and
  `generate_gif.jl --web` renders the animation at that size.
- An abstract in `CITATION.cff`.

### Changed
- The mission summary draws the low-latency periods and the event markers
  of a run, which were simulated but never plotted; the session figures
  carry the markers too.
- Every frame of the batch-routing animation states the mission clock, the
  link state, and the onboard and ground counts, in the live and archive
  hues of the static figures.

### Fixed
- Publication exports below about 100 mm were unusable: legend rows
  crowded the panels and labels overlapped. Short label forms and a
  label-aware height keep them legible; the design width renders as before.
- In-axis annotations move to the end of the axis the event rules leave
  free, and the delivery-delay requirement rule stops above its annotation
  block.
- The Lost strip of the mission summary rendered a lossless run as an empty
  panel; it carries integer ticks, a zero line clear of the frame, and
  states its count.
- The animation's frame budget rendered runs between one and two times its
  ceiling in full.
- The storage estimate counts the two new figure products.
- The mask expander reads the timeline on one task, which avoids a logged
  CSV.jl failure on the wide rows.

## [1.1.1] - 2026-09-30

### Changed
- The manual and the docstrings follow the writing conventions of 2.0.1:
  literature references carry their DOIs, the LISA conventions document is
  cited in its published issue (Baghi et al. 2026, arXiv:2603.22377),
  American spelling throughout, commands without `--project=.`, and author
  metadata with the name only. Code and behavior are those of 1.1.0.

### Fixed
- Robson, Cornish & Liu (2019) is cited by the paper's equation numbers:
  Eq. 13 for the instrument term, Eqs. 10 and 11 for `P_OMS` and `P_acc`
  (Eq. 1 before).

## [1.1.0] - 2026-09-11

### Added
- The manual on GitHub Pages (`stable` from the version tags, `dev` from
  `main`), and CI legs on macOS and Windows beside Linux.
- `dashboard.receiver_status_panel` (default `false`): the receiver's
  terminal status panel is opt-in.
- Specific exceptions at the public interfaces: `[CONFIG]` errors from
  `load_config`, `ArgumentError` for missing run inputs, and
  `TelemetryCore.StorageBudgetError` from the storage gate.
- Issue forms, a pull-request template, and `codecov.yml`.

### Changed
- Figures: the counterfactual FIFO drain is dotted reddish purple instead
  of the onboard-buffer signature; legends list only the series drawn and
  carry the edge style of the in-axis shading; the lost-batch strip is
  labeled "Lost batches".
- `Supervisor.mission_plan` leaves its argument unchanged; supervisor
  notices are `[SUPERVISOR]` logger records.
- The keyword `segment_duration_sec` replaces `seg_dur` in the emitter entry
  points and the instrument.
- Documentation: the clone URL is HTTPS; American spelling throughout.

### Fixed
- The post-processing wrappers exited silently on a missing run directory or
  malformed arguments; they report the cause and exit with status 1.
- A malformed `start_sim_time` in a run snapshot is reported instead of
  silently re-anchoring the time axis.

## [1.0.0] - 2026-09-10 and [0.9.0] - 2026-08-07

The releases before the repository went public, folded into one paragraph:
the end-to-end emitter–receiver simulation over a simulated deep-space link
with live-FIFO and archive-LIFO routing; Bernoulli and Gilbert–Elliott loss,
the disruption timeline, and the round-trip light time in the retransmission
loop; the contact schedule, event markers, scheduled generation gaps, and
the on-board recorder ceiling; the physical link-rate parameterization;
storage governance with a pre-run gate; supervised component tasks with
re-attachment after a failure; the alert-latency and delivery-delay
metrics; the filesystem analysis contract, the HDF5 and publication
exports, and run provenance (package version, git commit, platform); the
scenario library; `CITATION.cff` and `CONTRIBUTING.md`; static QA (Aqua,
ExplicitImports, JET) in the test suite. The package, module, and
repository were renamed to DeepSpaceTelemetry on 2026-08-02.

[Unreleased]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v3.6.1...HEAD
[3.6.1]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v3.6.0...v3.6.1
[3.6.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v3.5.1...v3.6.0
[3.5.1]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v3.5.0...v3.5.1
[3.5.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v3.4.0...v3.5.0
[3.4.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v3.3.2...v3.4.0
[3.3.2]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v3.3.1...v3.3.2
[3.3.1]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v3.3.0...v3.3.1
[3.3.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v3.2.1...v3.3.0
[3.2.1]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v3.2.0...v3.2.1
[3.2.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v3.1.2...v3.2.0
[3.1.2]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v3.1.1...v3.1.2
[3.1.1]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v3.1.0...v3.1.1
[3.1.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v3.0.1...v3.1.0
[3.0.1]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v3.0.0...v3.0.1
[3.0.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.11.0...v3.0.0
[2.11.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.10.0...v2.11.0
[2.10.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.9.0...v2.10.0
[2.9.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.8.0...v2.9.0
[2.8.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.7.0...v2.8.0
[2.7.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.6.2...v2.7.0
[2.6.2]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.6.1...v2.6.2
[2.6.1]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.6.0...v2.6.1
[2.6.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.5.0...v2.6.0
[2.5.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.4.0...v2.5.0
[2.4.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.3.1...v2.4.0
[2.3.1]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.3.0...v2.3.1
[2.3.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.2.0...v2.3.0
[2.2.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.1.1...v2.2.0
[2.1.2]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.1.1...v2.1.2
[2.1.1]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.1.0...v2.1.1
[2.1.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.0.1...v2.1.0
[2.0.2]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.0.1...v2.0.2
[2.0.1]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v2.0.0...v2.0.1
[2.0.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v1.2.0...v2.0.0
[1.2.2]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v1.2.1...v1.2.2
[1.2.1]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v1.1.0...v1.2.0
[1.1.1]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v1.1.0...v1.1.1
[1.1.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/compare/v0.9.0...v1.0.0
[0.9.0]: https://github.com/PaulGoG/DeepSpaceTelemetry.jl/releases/tag/v0.9.0
