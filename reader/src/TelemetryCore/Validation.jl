"""
    validate_config(cfg::AbstractDict)

Validates a live configuration before any directory is created or any
computation starts, and returns `cfg`; the safe intervals are documented in
`config.toml`, the scenario files and the manual. A value that would break
the pipeline raises a `[CONFIG]` `ArgumentError`; a runnable but suspicious
one emits a `@warn`.

Errors:
  - a missing required key: `simulation.start_sim_time` (with `speed_up`
    and `mission_wall_seconds` in wall mode, `mission_days` in tick mode),
    `telemetry.session_start` and `session_duration_hours`, the four core
    `[physics]` keys, and a link capacity
  - a span key of the other clock mode, and
    `dashboard.receiver_status_panel = true` in tick mode
  - every type, bound, and enumeration enforced by the accessors it calls:
    [`simulation_settings`](@ref) (with [`simulation_mode`](@ref),
    [`mission_wall_seconds`](@ref), [`mission_days_setting`](@ref)),
    [`storage_budget`](@ref), [`retention_settings`](@ref),
    [`telemetry_settings`](@ref),
    [`physics_settings`](@ref), [`loss_channel_settings`](@ref),
    [`disruption_event_settings`](@ref), [`contacts_settings`](@ref)
    (with [`event_marker_settings`](@ref)), [`label_settings`](@ref),
    [`ground_settings`](@ref), [`publication_settings`](@ref),
    [`post_processing_settings`](@ref), [`dashboard_settings`](@ref),
    [`supervision_settings`](@ref), and [`onboard_capacity`](@ref)
  - a non-positive `speed_up` or `[storage]` value, a negative
    `initial_downtime_days`, a non-integer `rng_seed`, a non-boolean
    `retention.enabled` or non-positive `[retention]` value, and a
    `retention.high_watermark_gb` above the storage budget
  - a `sample_rate × segment_duration_sec` that is not an integer to 10⁻⁹
    (to two units in the last place of the product from 2²² samples per
    segment on, at most a quarter of a sample): the payload rows would
    leave the grid of the row tables; and one of 2⁵¹ samples or more, where
    one unit in the last place of the product is half a sample or more and
    the test no longer tells an integer product; and a batch of 2⁶³ payload
    rows or more (`batch_size` times the samples of a segment), which the
    row count of a batch does not hold
  - a `[[labels]]` row whose instant on the payload grid lies 2⁵³ ms or more
    after the payload origin, and a marker 2⁵³ payload rows or more from it;
    the origin is that of the run to come ([`configured_payload_origin`](@ref))
  - a gap in generation that the content clock of the emitter can reach
    (one that starts no later than one segment after the end of the
    mission or after the end of an earlier such gap) and whose end, taken
    one segment later, lies 2⁶³ payload rows or more after the payload
    origin: the hole feed and the gap table record the row of that end
  - a mission span that rounds to 0 ms
  - under the daily generator with a seasonal extension of 1 s or more, a
    `contacts.season_period_days` for which the seasonal phase
    `2π (day of year − peak) / period` is not finite on some day of a year
    (a period below about 10⁻³⁰⁵ days)
  - `data_source = "external"` with a missing file, with a file in UTF-16 or
    UTF-32, with a header that names a column to be read more than once
    (padding and quotes apart), or with an `external_data_columns` entry
    absent from its header
  - the retired keys of `REMOVED_CONFIG_KEYS`, rejected with the
    replacement named
  - a value that is no array where the schema holds an array of tables
    (`TABLE_ARRAY_KEYS` and `[[labels]]`), and a value that is no table
    where it holds a section (`[[disruption]]` for `[[disruption.events]]`)

Warnings:
  - the rate pair with a shaped `bandwidth_profile` (the profile mean scales
    a rate the pass sustains; the warning states the capacity of one nominal
    pass against the daily production)
  - `initial_downtime_days`, or the longest interval without ground
    contact, beyond the on-board recorder capacity
  - with packet loss enabled, Gilbert–Elliott `p_bad_to_good = 0` (the
    channel never recovers), and loss saturation: the worst-state
    per-attempt loss times the largest `loss_multiplier` reaches 1, so every
    transfer fails in that regime
  - under the daily generator, a `telemetry.session_duration_hours` that
    rounds to 0 s (the window has no length where neither the seasonal
    extension nor an exception gives it one)
  - disruption events that start at or after mission end (they never
    fire, but for a gap in generation within reach of the content clock of
    the emitter, which may open), black out the link to mission end, or
    have their blackout +
    recovery tail truncated by it; overlapping events (capacity composes as
    the minimum, the loss multiplier as the maximum); `loss_multiplier < 1`
    (no effect) or NaN (no loss while the event is active)
  - `max_inflight_batches` below ⌈S/T⌉ + 1, `S` the segment duration and
    `T` the nominal batch transfer time (the emitter refills the link once
    per segment, and the link idles between two refills)
  - `post_processing.state_raster` with `generate_mask_timeline` disabled
    (the raster is drawn from the mask timeline and is skipped)
  - unrecognized sections and keys, which would otherwise fall back to
    their defaults unnoticed
"""
function validate_config(cfg::AbstractDict)
    # Retired keys first, so that the typo sweep below sees only live keys.
    for (section, key) in keys(REMOVED_CONFIG_KEYS)
        content = get(cfg, section, nothing)
        content isa AbstractDict && reject_removed_key(content, section, key)
    end
    # Unrecognized-key sweep. Every section of the schema is a table but
    # `labels`, an array of tables checked below.
    require_section_tables(cfg)
    for (section, content) in cfg
        if !haskey(KNOWN_CONFIG_KEYS, section)
            @warn "[CONFIG] Unrecognized section [$section] — its keys are ignored."
        elseif !(section in FREE_FORM_SECTIONS) && content isa AbstractDict
            for key in keys(content)
                key in KNOWN_CONFIG_KEYS[section] ||
                    @warn "[CONFIG] Unrecognized key $section.$key — ignored."
            end
        end
    end
    # The arrays of tables, checked as arrays where they are first read.
    for (i, e) in enumerate(
        checked_table_array(
            get(get(cfg, "disruption", Dict{String,Any}()), "events", Any[]),
            "disruption.events",
        ),
    )
        e isa AbstractDict || continue
        for key in keys(e)
            key in KNOWN_EVENT_KEYS ||
                @warn "[CONFIG] Unrecognized key disruption.events[$i].$key — ignored."
        end
    end
    for (i, e) in enumerate(
        checked_table_array(
            get(get(cfg, "events", Dict{String,Any}()), "markers", Any[]),
            "events.markers",
        ),
    )
        e isa AbstractDict || continue
        for key in keys(e)
            key in KNOWN_MARKER_KEYS ||
                @warn "[CONFIG] Unrecognized key events.markers[$i].$key — ignored."
        end
    end
    for (i, e) in enumerate(checked_table_array(get(cfg, "labels", Any[]), "labels"))
        e isa AbstractDict || continue
        for key in keys(e)
            key in KNOWN_LABEL_KEYS ||
                @warn "[CONFIG] Unrecognized key labels[$i].$key — ignored."
        end
    end
    contacts_section = get(cfg, "contacts", Dict{String,Any}())
    for (list, known) in KNOWN_CONTACT_ENTRY_KEYS
        for (i, e) in enumerate(
            checked_table_array(get(contacts_section, list, Any[]), "contacts.$list"),
        )
            e isa AbstractDict || continue
            for key in keys(e)
                key in known ||
                    @warn "[CONFIG] Unrecognized key contacts.$list[$i].$key — ignored."
            end
        end
    end

    sim = get(cfg, "simulation", Dict{String,Any}())
    tel = get(cfg, "telemetry", Dict{String,Any}())
    phy = get(cfg, "physics", Dict{String,Any}())

    # Required keys of a live configuration.
    mode = simulation_mode(cfg)
    for (section, sec_name, required) in (
        (
            sim,
            "simulation",
            mode == "tick" ? ("start_sim_time",) : ("speed_up", "start_sim_time"),
        ),
        (tel, "telemetry", ("session_start", "session_duration_hours")),
        (
            phy,
            "physics",
            ("data_source", "sample_rate", "segment_duration_sec", "batch_size"),
        ),
    )
        for key in required
            haskey(section, key) ||
                config_error("[CONFIG] Missing required key $sec_name.$key.")
        end
    end

    haskey(tel, "max_batches_per_hour") ||
        (haskey(tel, "downlink_kbps") && haskey(tel, "onboard_data_rate_kbps")) ||
        config_error(
            "[CONFIG] Missing link capacity: give telemetry.max_batches_per_hour or the pair telemetry.downlink_kbps + telemetry.onboard_data_rate_kbps.",
        )

    # -- [simulation] --
    # A span key of the other mode is an error.
    if mode == "tick"
        for key in ("speed_up", "mission_wall_seconds")
            haskey(sim, key) && config_error(
                "[CONFIG] simulation.$key has no meaning in simulation.mode = \"tick\": the mission spans simulation.mission_days of logical time; remove it.",
            )
        end
        mission_days_setting(cfg)
        dashboard_settings(cfg).receiver_status_panel && config_error(
            "[CONFIG] dashboard.receiver_status_panel needs the wall clock: set it false in simulation.mode = \"tick\".",
        )
    else
        haskey(sim, "mission_days") && config_error(
            "[CONFIG] simulation.mission_days is read in simulation.mode = \"tick\" only: in wall mode the span is mission_wall_seconds × speed_up; remove it.",
        )
    end
    simulation = simulation_settings(cfg)
    mission_days = simulation.mission_days
    downtime = simulation.initial_downtime_days
    t_start = simulation.start_sim_time
    # The horizon of the mission clock is the epoch plus the span, rounded to
    # the millisecond, and lies after the epoch.
    round(Int, mission_days * MS_PER_DAY) >= 1 || config_error(
        "[CONFIG] The mission spans $mission_days days, which rounds to 0 ms: the mission clock needs a horizon at least 1 ms after its epoch (simulation.mission_days, or simulation.mission_wall_seconds × simulation.speed_up).",
    )
    storage_budget(cfg)

    # -- [physics] --
    physics = physics_settings(cfg)
    segment_duration_sec = physics.segment_duration_sec
    n_samples = physics.sample_rate * segment_duration_sec
    # The product of two decimal inputs, each rounded to Float64, lies within
    # one unit in its last place of the exact product (less than 1.5 units
    # before the product is rounded). From 2⁵¹ samples on that unit is half a
    # sample or more: the grid test below would refuse an integer product
    # that came out half a sample off, and from 2⁵² on it could refuse
    # nothing. An infinite product has no sample count.
    n_samples < 2.0^51 || config_error(
        "[CONFIG] physics.sample_rate × physics.segment_duration_sec = $n_samples: a segment holds fewer than 2⁵¹ samples.",
    )
    # 10⁻⁹ of a sample, or two units in the last place of the product where
    # that is larger, from 2²² samples on: the product of two decimal inputs
    # lies up to two units from the integer it stands for. Never more than a
    # quarter of a sample: from 2⁵⁰ samples on two units reach one half, and
    # a half-integer product would pass.
    abs(n_samples - round(n_samples)) <= min(0.25, max(1e-9, 2 * eps(n_samples))) ||
        config_error(
            "[CONFIG] physics.sample_rate × physics.segment_duration_sec = $n_samples is not an integer: a segment would hold $(round(Int, n_samples)) samples, and the payload rows would no longer lie at (r − 1) / sample_rate, as the row tables (masks/gaps.csv, holes.csv, label_spans.csv) and the payload_row stamps require. Choose values whose product is an integer.",
        )
    # The rows of a batch are counted as an integer (`points_per_batch`):
    # from 2⁶³ on the product of the two counts would wrap. The samples are
    # rounded as that count rounds them: a product the grid test accepts can
    # lie below its integer.
    batch_rows = physics.batch_size * round(n_samples)
    batch_rows < 2.0^63 || config_error(
        "[CONFIG] physics.batch_size × physics.sample_rate × physics.segment_duration_sec = $batch_rows: a batch holds fewer than 2⁶³ payload rows.",
    )
    if physics.data_source == "external"
        ext_path =
            isabspath(physics.external_data_path) ? physics.external_data_path :
            joinpath(PROJECT_ROOT[], physics.external_data_path)
        isfile(ext_path) || config_error(
            "[CONFIG] physics.data_source = \"external\" but external_data_path not found: $ext_path",
        )
        header = try
            csv_header(ext_path)
        catch e
            file_fault(e) || rethrow()
            config_error(
                "[CONFIG] physics.external_data_path cannot be read ($ext_path): $(first(split(sprint(showerror, e), '\n')))",
            )
        end
        repeated = ambiguous_names(header, physics.external_data_columns)
        isempty(repeated) || config_error(
            "[CONFIG] The header of physics.external_data_path names a column more than once, padding and quotes apart: $(join(repeated, ", ")) ($ext_path).",
        )
        if !isempty(physics.external_data_columns)
            missing_columns = setdiff(physics.external_data_columns, header)
            isempty(missing_columns) || config_error(
                "[CONFIG] physics.external_data_columns not found in $ext_path: $(join(missing_columns, ", ")) (header: $(join(header, ", "))).",
            )
        end
    end

    # -- [telemetry] --
    tel_settings = telemetry_settings(cfg)
    # A physical link rate is sustained across the pass; a shaped profile
    # scales it by the profile mean and the daily balance changes regime.
    balance = capacity_balance(cfg)
    if balance.rate_form && tel_settings.bandwidth_profile != "flat"
        @warn "[CONFIG] telemetry.downlink_kbps / onboard_data_rate_kbps state a physical link rate, which the pass sustains, " *
              "but telemetry.bandwidth_profile = \"$(tel_settings.bandwidth_profile)\" scales it by the pass profile " *
              "(mean $(round(balance.profile_mean, digits = 2)) over the pass): " *
              "$(count_text(balance.capacity_per_pass)) batches per $(balance.pass_hours) h nominal pass against " *
              "$(count_text(balance.produced_per_day)) produced per day. Use \"flat\" for the physical link; " *
              "a shaped profile with max_batches_per_hour is the abstraction of a partially usable pass."
    end
    # The emitter refills the link once per segment. Unless the batches
    # waiting behind the one in service outlast a segment, the link empties
    # between two refills and idles with a backlog on board. In nominal
    # transfer times (n − 1)·T ≥ S holds for n ≥ ⌈S/T⌉ + 1; the count is a
    # lower bound, since a batch that awaits a retry keeps its place in the
    # window. The margin keeps a ratio that rounds just above an integer
    # from asking for one batch more, and passes a ratio up to 10⁻⁹ above
    # one. The count is kept in floating point, since the ratio of a
    # configuration with a transfer time far below a segment exceeds the
    # integer range.
    transfer_sec = tel_settings.nominal_batch_transfer_sec
    needed = ceil(segment_duration_sec / transfer_sec - 1e-9) + 1
    if tel_settings.max_inflight_batches < needed
        @warn "[CONFIG] telemetry.max_inflight_batches = $(tel_settings.max_inflight_batches): the emitter places batches on the link once per segment ($(segment_duration_sec) s), and the batches waiting behind the one in service last $(round((tel_settings.max_inflight_batches - 1) * transfer_sec, digits = 1)) s at full capacity, less than a segment, so the link can empty and idle until the next segment boundary. " *
              "At least $(count_text(needed)) batches in flight are needed to keep the link served."
    end

    # -- [contacts], [[events.markers]], [[labels]], [ground], [post_processing.publication] --
    contact_plan = contacts_settings(cfg)
    if contact_plan.seasonal_extension_hours > 0 && !(
        contacts_section isa AbstractDict &&
        haskey(contacts_section, "season_peak_day_of_year")
    )
        @warn "[CONFIG] contacts.seasonal_extension_hours > 0 without contacts.season_peak_day_of_year: the default peak day is 172, while the shipped scenarios set 89 (manual, Physics page)."
    end
    # The daily window is counted in whole seconds. One that rounds to none
    # has no length on a date where neither the seasonal term nor an
    # exception gives it one: runnable, and worth a word.
    if isempty(contact_plan.passes) && tel_settings.session_duration.value == 0
        @warn "[CONFIG] telemetry.session_duration_hours rounds to 0 s: the daily contact window has no length on a date where neither contacts.seasonal_extension_hours nor an entry of [[contacts.exceptions]] gives it one."
    end
    # The daily generator extends the pass by the cosine of the seasonal
    # phase 2π (day of year − peak) / period, taken up to `farthest` days
    # from the peak day: it is finite on every day of a year, or refused.
    # Judged here and not where the key is read: a snapshot is read as it
    # ran.
    farthest = max(
        contact_plan.season_peak_day_of_year - 1.0,
        366.0 - contact_plan.season_peak_day_of_year,
    )
    isempty(contact_plan.passes) &&
        round(Int, 3600 * contact_plan.seasonal_extension_hours) != 0 &&
        !isfinite(2π * farthest / contact_plan.season_period_days) &&
        config_error(
            "[CONFIG] contacts.season_period_days = $(contact_plan.season_period_days) is too short: the seasonal phase 2π · days / period is not finite $farthest days from season_peak_day_of_year = $(contact_plan.season_peak_day_of_year).",
        )
    # Label rows and marker instants are placed on the payload grid when the
    # run starts (label_spans.csv, markers.csv): each must be countable
    # there. The end of a span is the instant of the row after its last; its
    # offset is rounded as that instant is (`payload_row_time`). The origin
    # is the one the run will have: its plan computes it from the epoch and
    # the downtime, whatever [provenance] a reused snapshot carries.
    origin = configured_payload_origin(cfg)
    for (i, span) in enumerate(label_settings(cfg)),
        (key, row) in
        (("label_start_index", span.row_first), ("label_end_index", span.row_last))

        offset_ms = round(1000.0 * row / physics.sample_rate)
        offset_ms < maxintfloat(Float64) || config_error(
            "[CONFIG] labels[$i].$key = $row lies $(offset_ms / 1000) s after the payload origin at physics.sample_rate = $(physics.sample_rate) Hz, beyond the millisecond grid: a payload row lies below 2⁵³ ms (9.0·10¹² s).",
        )
    end
    for marker in event_marker_settings(cfg)
        rows = Dates.value(marker.time - origin) * physics.sample_rate / 1000
        abs(rows) < maxintfloat(Float64) || config_error(
            "[CONFIG] events.markers: the time of the marker \"$(marker.label)\" ($(marker.time)) lies $rows payload rows from the payload origin at physics.sample_rate = $(physics.sample_rate) Hz: a payload row is counted below 2⁵³.",
        )
    end
    ground_settings(cfg)
    publication_settings(cfg)

    # -- on-board recorder against the contact schedule --
    capacity = onboard_capacity(cfg)
    if downtime > capacity.days
        @warn "[CONFIG] simulation.initial_downtime_days = $downtime exceeds the on-board recorder capacity ($(capacity.days) days): pre-populated batches beyond $(capacity.batches) are discarded."
    end
    t_end = t_start + Millisecond(round(Int, mission_days * MS_PER_DAY))
    windows = contact_windows(visibility_model(cfg), t_start, t_end)
    longest_gap_hours = 0.0
    previous_stop = t_start - Millisecond(round(Int, downtime * MS_PER_DAY))
    for w in windows
        longest_gap_hours =
            max(longest_gap_hours, (w.start - previous_stop).value / MS_PER_HOUR)
        previous_stop = max(previous_stop, w.stop)
    end
    # Data produced after the last contact accumulates until the mission end.
    longest_gap_hours = max(longest_gap_hours, (t_end - previous_stop).value / MS_PER_HOUR)
    if longest_gap_hours > 24 * capacity.days
        @warn "[CONFIG] The longest interval without ground contact ($(round(longest_gap_hours, digits = 1)) h) exceeds the on-board recorder capacity ($(24 * capacity.days) h of production): the emitter discards data once the buffer is full."
    end

    # -- [packet_loss] --
    loss = loss_channel_settings(cfg)
    events = disruption_event_settings(cfg)
    if loss.enabled
        if loss.model == "gilbert_elliott" && loss.p_bad_to_good == 0.0
            @warn "[CONFIG] packet_loss.p_bad_to_good = 0: once the channel enters the BAD state it never recovers."
        end
        p_worst = loss.model == "gilbert_elliott" ? loss.p_loss_bad : loss.p_loss
        # A NaN multiplier is reported below; it must not hide the others.
        max_mult = maximum(
            (
                ev.loss_multiplier for
                ev in events if ev.affects == "link" && !isnan(ev.loss_multiplier)
            );
            init = 1.0,
        )
        if p_worst * max_mult >= 1.0
            regime =
                max_mult > 1.0 ?
                "while a disruption loss multiplier (× $max_mult) is active" :
                "at all times"
            @warn "[CONFIG] Loss saturation: worst-state per-attempt loss $p_worst × multiplier reaches ≥ 1 — every transfer fails $regime; affected batches exhaust max_retries and land in lost/."
        end
    end

    # -- [disruption] --
    # The gaps in generation that the content clock of the emitter can
    # reach. The clock runs up to one segment past the end of the mission
    # and jumps to the end of each gap it opens, rounded up to the segment
    # grid, where it may stand inside the next gap and open that one too.
    # The emitter logs the end of a gap ahead of the mission clock, and the
    # hole feed and the gap table place it on the payload grid
    # (`payload_time_row`): its row must be a 64-bit integer. The end is
    # taken one whole segment later, an upper bound of its rounding.
    segment_ms = ceil(Int, 1000 * segment_duration_sec)
    reach = t_start + Millisecond(round(Int, mission_days * MS_PER_DAY) + segment_ms)
    gaps_by_start = sort!(
        [
            (
                t_start + Millisecond(round(Int, ev.start_day * MS_PER_DAY)),
                Millisecond(round(Int, ev.duration_hours * MS_PER_HOUR)),
                i,
            ) for (i, ev) in enumerate(events) if ev.affects == "generation"
        ];
        by = first,
    )
    reached = Set{Int}()
    for (gap_start, span, i) in gaps_by_start
        gap_start <= reach || break
        gap_ms = Dates.value(gap_start + span - origin) + segment_ms
        rows = gap_ms * physics.sample_rate / 1000
        rows < 2.0^63 || config_error(
            "[CONFIG] disruption.events[$i]: the end of the gap in generation, taken one segment later as the emitter rounds it up to the segment grid, lies $rows payload rows after the payload origin at physics.sample_rate = $(physics.sample_rate) Hz. The hole feed and the gap table record the row of that end, which is counted below 2⁶³ (9.2·10¹⁸).",
        )
        push!(reached, i)
        reach = max(reach, gap_start + span + Millisecond(segment_ms))
    end
    event_windows = Tuple{Float64,Float64,Int}[] # (start_h, end_h incl. ramp, event index)
    for (i, ev) in enumerate(events)
        link = ev.affects == "link"
        if link && isnan(ev.loss_multiplier)
            @warn "[CONFIG] disruption.events[$i].loss_multiplier is NaN: no transfer is lost while the event is active."
        elseif link && ev.loss_multiplier < 1.0
            @warn "[CONFIG] disruption.events[$i].loss_multiplier < 1 has no effect: the loss multiplier of an event is at least 1."
        end
        end_h = ev.start_day * 24.0 + ev.duration_hours + ev.recovery_hours
        if ev.start_day >= mission_days && i in reached
            # A gap in generation at or after the end of the mission that
            # the content clock of the emitter can still reach.
            @warn "[CONFIG] disruption.events[$i] starts on mission day $(ev.start_day), at or after the end of the mission ($(round(mission_days, digits=2)) days), within reach of the content clock of the emitter (one segment past that end, or past the end of an earlier gap in generation): its gap may be opened and logged ahead of the mission clock."
        elseif ev.start_day >= mission_days
            # Inclusive boundary: an event at the exact final instant is
            # never simulated either.
            @warn "[CONFIG] disruption.events[$i] starts on mission day $(ev.start_day) but the mission spans only $(round(mission_days, digits=2)) days: the event never fires."
        elseif !link
            # A generation gap has no severity or recovery: the link checks
            # below do not apply to it.
        elseif ev.severity >= 1.0 &&
               ev.start_day * 24.0 + ev.duration_hours >= mission_days * 24.0
            @warn "[CONFIG] disruption.events[$i] blacks out the link from day $(ev.start_day) to mission end: no batch after the event onset will ever reach the ground."
        elseif end_h > mission_days * 24.0
            @warn "[CONFIG] disruption.events[$i] extends beyond mission end (blackout + recovery reach day $(round(end_h / 24.0, digits=2)) of $(round(mission_days, digits=2))): the tail is truncated and never observed."
        end
        link && push!(event_windows, (ev.start_day * 24.0, end_h, i))
    end
    # Each event against the one that ends last among those starting before
    # it: an event inside a long one overlaps it whatever lies between.
    sort!(event_windows, by = first)
    if !isempty(event_windows)
        (_, latest_end, i_latest) = event_windows[1]
        for (start_k, end_k, i_k) in event_windows[2:end]
            if start_k < latest_end
                @warn "[CONFIG] disruption.events[$i_latest] and disruption.events[$i_k] overlap in time: link capacity composes as the minimum over active events and the loss multiplier as their maximum — verify this is the intended physics."
            end
            end_k > latest_end && ((latest_end, i_latest) = (end_k, i_k))
        end
    end

    # -- [supervision] --
    supervision_settings(cfg)

    # -- [dashboard] / [post_processing] --
    dashboard_settings(cfg)
    post_processing = post_processing_settings(cfg)
    if post_processing.figures.state_raster && !post_processing.generate_mask_timeline
        @warn "[CONFIG] post_processing.state_raster = true with post_processing.generate_mask_timeline = false: the raster is drawn from the mask timeline and is skipped."
    end

    # -- [retention] --
    retention_settings(cfg)

    return cfg
end
