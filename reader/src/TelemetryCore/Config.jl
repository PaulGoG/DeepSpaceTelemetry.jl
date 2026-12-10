# --- Configuration Management ---
"""
    load_config(path::String = "") -> Dict{String,Any}

The parsed TOML configuration at `path`. A relative path resolves against
the current directory first, then the project root; an empty `path` reads
`config.toml` by the same rule. A missing or unparsable file raises a
`[CONFIG]` `ArgumentError`.
"""
function load_config(path::String = "")
    if isempty(path)
        path =
            isfile("config.toml") ? "config.toml" : joinpath(PROJECT_ROOT[], "config.toml")
    elseif !isabspath(path) && !isfile(path)
        # Root fallback, as for contacts.schedule_csv, so that
        # `run_full_sim.jl scenario.toml` works from any directory.
        candidate = joinpath(PROJECT_ROOT[], path)
        isfile(candidate) && (path = candidate)
    end
    isfile(path) || config_error("[CONFIG] Configuration file not found at $path")
    try
        return TOML.parsefile(path)
    catch e
        config_error("[CONFIG] Failed to parse $path as TOML: $(sprint(showerror, e))")
    end
end

"""
    csv_column_name(field::AbstractString) -> String

A column name of a CSV header as the package compares it: surrounding
whitespace, the no-break space included, and surrounding double quotes
removed. The validation of a header ([`csv_header`](@ref)) and the reader of
the external series apply the same rule, so that a column the one accepts is
the column the other reads.
"""
csv_column_name(field::AbstractString) = String(strip(strip(strip(field), '"')))

"""
    repeated_names(names) -> Vector{String}

The names that `names` holds more than once, each once, in the order of
their first occurrence. Empty names are left out: the parser numbers the
columns that have none.
"""
repeated_names(names) =
    unique!(String[name for name in names if !isempty(name) && count(==(name), names) > 1])

"""
    ambiguous_names(header, columns) -> Vector{String}

The names an external series is read by that `header` holds more than once:
those of `columns`, or [`PAYLOAD_COLUMN_DEFAULT`](@ref) under an empty list,
each once, in that order. A column is taken at the place of its name in the
header, so a name the header repeats does not say which column is meant. A
repeated name among the columns that are not read is none of these.
"""
ambiguous_names(header, columns) =
    intersect(isempty(columns) ? [PAYLOAD_COLUMN_DEFAULT] : columns, repeated_names(header))

"""
    file_fault(e) -> Bool

Whether an exception raised while a configured CSV file is read is a fault
of the file: rows the parser refuses (`CSV.ParseError`), a file that cannot
be opened (`SystemError`), a header or an encoding the parser cannot take
(`ArgumentError`). The readers turn these into `[CONFIG]` errors that name
the file and rethrow anything else.
"""
file_fault(e) = e isa Union{CSV.ParseError,ArgumentError,SystemError}

"""
    schedule_duration(cell)

The `DurationHours` cell of a contact-schedule CSV as hours. A column that
holds a cell the parser cannot read as a number arrives as text, and each
cell is then judged by itself: a decimal literal (ASCII digits with an
optional sign, decimal point and exponent) that `Float64` holds gives its
`Float64`, and any other text is returned as it stands, for the caller to
refuse with its row. Hexadecimal floats, `Inf` and `NaN`, which
`tryparse(Float64, cell)` would read, are no decimal literals; nor are
digits outside ASCII, which the parser of `Float64` does not read; and a
literal beyond the range of `Float64` (`1e400`) has no value. A cell that is
no text is returned unchanged.
"""
function schedule_duration(cell::AbstractString)
    occursin(r"^[+-]?([0-9]+\.?[0-9]*|\.[0-9]+)([eE][+-]?[0-9]+)?\z", cell) ||
        return String(cell)
    return something(tryparse(Float64, cell), String(cell))
end
schedule_duration(cell) = cell

"""
    csv_header(path::AbstractString) -> Vector{String}

The column names of a CSV file as the parser reads its header: the first row
of the file read as text, before the parser numbers the names it finds
repeated and names the columns that have none, each cell as
[`csv_column_name`](@ref) compares it. A column without a name gives an empty
string, a file without rows an empty vector. The delimiter is detected, empty
lines before the header are passed over, and quoted names, line ends and a
UTF-8 byte-order mark are read as in the table itself: the header judged is
the header the table is read by. Malformed quoting in that row is a
`CSV.ParseError`. A file in UTF-16 or UTF-32 ([`wide_encoding`](@ref)) is an
`ArgumentError`. The callers report both with the other faults of the file
([`file_fault`](@ref)). The parser indexes the rows of the whole file for
each read, about 17 bytes a row.
"""
function csv_header(path::AbstractString)
    row = CSV.read(
        path,
        DataFrame;
        header = false,
        limit = 1,
        types = String,
        stringtype = String,
        stripwhitespace = true,
        on_error = :error,
    )
    isempty(row) && return String[]
    wide_encoding(path) && throw(
        ArgumentError(
            "the first rows hold NUL characters or a UTF-16 byte-order mark: the file is not UTF-8 text",
        ),
    )
    return String[csv_column_name(coalesce(cell, "")) for cell in row[1, :]]
end

"""
    wide_encoding(path::AbstractString) -> Bool

Whether a CSV file is in UTF-16 or UTF-32, judged by its first two rows as
the parser reads them, as text. Such a file reads as UTF-8 text with a NUL
character beside every ASCII character it holds: the header row holds one
wherever it holds a delimiter or an ASCII letter, and the line end of the
header leaves one at the head of the second row (little-endian) or at the
end of the first (big-endian). A byte-order mark opens the first cell with
the bytes `FF FE` or `FE FF`. The test is therefore a NUL in the header row,
a NUL in the first cell of the second row, or a mark; a NUL in another cell
of a UTF-8 file, in a column of text, is none of these. The rows are read
after decompression, as the table is, and without the test of their length.
The test is a heuristic on what the parser makes of the bytes. A line end
gives such a file away whatever its text; what the test does not recognise is
a header alone, without a mark, a line end, a delimiter or an ASCII
character, a file without a data row.
"""
function wide_encoding(path::AbstractString)
    rows = CSV.read(
        path,
        DataFrame;
        header = false,
        limit = 2,
        types = String,
        stringtype = String,
        on_error = :collect,
    )
    isempty(rows) && return false
    mark = first(codeunits(coalesce(rows[1, 1], "")), 2)
    (mark == [0xff, 0xfe] || mark == [0xfe, 0xff]) && return true
    any(cell -> !ismissing(cell) && '\0' in cell, rows[1, :]) && return true
    return size(rows, 1) >= 2 && '\0' in coalesce(rows[2, 1], "")
end

"""
    csv_row_count(path::AbstractString) -> Int

The number of rows under the header of a CSV file, as the parser counts
them: an empty line is no row, and a line ends at a line feed, at a carriage
return or at both. No column is read; the parser indexes the rows of the
whole file, as for [`csv_header`](@ref). A row with more or fewer fields
than the header, or malformed quoting, is a `CSV.ParseError`.
"""
csv_row_count(path::AbstractString) =
    length(CSV.File(path; select = Int[], stripwhitespace = true, on_error = :error))

"""
    read_schedule_csv(path::AbstractString) -> DataFrame

The table of a contact-schedule CSV (`contacts.schedule_csv`):
comma-separated, its `Start` column as text whatever the form of the cells,
so that the instants are parsed, and reported when they do not parse, by one
function ([`parsed_datetime`](@ref)). The header may be quoted, padded with
spaces, or preceded by a byte-order mark. A file that cannot be read as such
a table ([`file_fault`](@ref)), one with a row of more or fewer fields than
its header or one that cannot be opened among them, is a `[CONFIG]` error.
The columns and the number of rows are not checked here.
"""
function read_schedule_csv(path::AbstractString)
    return try
        CSV.read(
            path,
            DataFrame;
            delim = ',',
            types = Dict(:Start => String),
            validate = false,
            stringtype = String,
            stripwhitespace = true,
            on_error = :error,
        )
    catch e
        file_fault(e) || rethrow()
        config_error(
            "[CONFIG] contacts.schedule_csv cannot be read as a comma-separated table ($path): $(first(split(sprint(showerror, e), '\n')))",
        )
    end
end

"""
    load_run_config_with_source(run_dir::String) -> Tuple{Dict{String,Any},String}

The configuration that produced a run, parsed from the run's own
`config_snapshot.toml`, and its source, always `"snapshot"`. The second
value is kept for the `config_source` attribute of the HDF5 export. A
missing or unparsable snapshot raises a `[CONFIG]` `ArgumentError`: the
directory is not a run of this package.
"""
function load_run_config_with_source(run_dir::String)
    snapshot = joinpath(run_dir, "config_snapshot.toml")
    isfile(snapshot) || config_error(
        "[CONFIG] No config_snapshot.toml in $run_dir: " *
        "not a run directory of this package.",
    )
    parsed = try
        TOML.parsefile(snapshot)
    catch e
        e isa TOML.ParserError || rethrow()
        config_error(
            "[CONFIG] Unparsable config_snapshot.toml in $run_dir: " * sprint(showerror, e),
        )
    end
    return parsed, "snapshot"
end

"""
    load_run_config(run_dir::String)

The configuration that produced a given run, read from its own
`config_snapshot.toml` ([`load_run_config_with_source`](@ref) without the
source). Post-processing reads this and not [`load_config`](@ref): an edit
of `config.toml` would re-parametrize the analysis of old runs (disruption
windows, session times, physics rates).
"""
load_run_config(run_dir::String) = first(load_run_config_with_source(run_dir))

"""
    mask_timeline_path(run_dir::String) -> String

Path of the batch-state timeline `masks/telemetry_mask_timeline.csv` of a run.
"""
mask_timeline_path(run_dir::String) =
    joinpath(run_dir, "masks", "telemetry_mask_timeline.csv")

"""
    read_mask_timeline(run_dir::String) -> DataFrame

The batch-state timeline of a run as a table, one wide row per event
snapshot. Read on a single task: CSV.jl's multithreaded chunking logs a
failure on that shape before falling back to one task anyway.
"""
read_mask_timeline(run_dir::String) = read_table(mask_timeline_path(run_dir); ntasks = 1)

# --- Checked config coercions ---
"""
    checked_number(v, name::String; finite::Bool = false) -> Float64

Coerces a config value to `Float64`, aborting with a `[CONFIG]` error naming
the key when the TOML value is not numeric (e.g. a quoted `"3600"`). With
`finite`, an infinite value is refused as well (TOML reads `inf` as a
float, and an integer literal beyond the range of Float64 becomes one): the
keys whose value is converted to an instant, a period or a count set it,
since the conversion to an integer fails on one. A `NaN` passes: it fails
the bounds of the keys that have them.
"""
function checked_number(v, name::String; finite::Bool = false)
    (v isa Real && !(v isa Bool)) ||
        config_error("[CONFIG] $name must be a number (got $(repr(v))).")
    # Judged after the conversion: an integer literal beyond the range of
    # Float64 is finite as it is read and infinite as a Float64.
    value = Float64(v)::Float64
    (finite && isinf(value)) &&
        config_error("[CONFIG] $name must be finite (got $(repr(v))).")
    return value
end

"""
    checked_span(value::Real, unit::Symbol, name::String) -> Float64

`value`, a span of mission time in the unit `:h`, `:days` or `:s`, when it
lies on the millisecond grid: below 2⁵³ ms in magnitude, beyond which
Float64 no longer counts the milliseconds. A longer span is a `[CONFIG]`
error that names `name`, the configuration key or the file cell it comes
from, with the bound in that unit. Every key whose value becomes an instant
or a period of the mission clock passes through it; a span that is the
product of two keys (the mission span in wall mode, the span of a batch, the
round-trip light time) is held to the same limit where the product is
formed. No later conversion to a count of milliseconds then meets a number
it cannot hold. A `NaN` is refused as well; the callers apply their own
bounds first, which a `NaN` fails.
"""
function checked_span(value::Real, unit::Symbol, name::String)
    ms_per_unit, bound =
        unit === :h ? (MS_PER_HOUR, "2.5·10⁹ h") :
        unit === :days ? (MS_PER_DAY, "1.04·10⁸ days") :
        unit === :s ? (1000, "9.0·10¹² s") :
        throw(ArgumentError("unit must be :h, :days or :s (got $(repr(unit)))."))
    # In floating point: an integer value times the unit could wrap.
    span = Float64(value)
    abs(ms_per_unit * span) < maxintfloat(Float64) || config_error(
        "[CONFIG] $name = $value $unit is beyond the millisecond grid: a duration is below 2⁵³ ms ($bound).",
    )
    return span
end

"""
    checked_integer(v, name::String) -> Int

Coerces a config value to `Int` with a `[CONFIG]` error naming the key on
non-integer TOML values (strings, floats, booleans) and on an integer beyond
the range of `Int`, which the TOML parser returns as an `Int128` or a
`BigInt`.
"""
function checked_integer(v, name::String)
    (v isa Integer && !(v isa Bool)) ||
        config_error("[CONFIG] $name must be an integer (got $(repr(v))).")
    typemin(Int) <= v <= typemax(Int) || config_error(
        "[CONFIG] $name = $v is beyond the range of a $(Sys.WORD_SIZE)-bit integer.",
    )
    return Int(v)::Int
end

"""
    checked_string(v, name::String) -> String

Coerces a config value to `String` with a `[CONFIG]` error naming the key when
the TOML value is not a string.
"""
function checked_string(v, name::String)
    v isa AbstractString ||
        config_error("[CONFIG] $name must be a string (got $(repr(v))).")
    return String(v)::String
end

"""
    checked_table_array(v, name::String) -> AbstractVector

Returns `v` when the config value is an array, as `[[name]]` gives it in
TOML, and aborts with a `[CONFIG]` error naming the key otherwise. A string
iterates as well as an array does: without this check an empty one reads as
no entries. [`validate_config`](@ref) applies it to a live configuration;
the accessors, which also read the snapshots of earlier runs, do not.
"""
function checked_table_array(v, name::String)
    v isa AbstractVector ||
        config_error("[CONFIG] $name must be an array of tables (got $(repr(v))).")
    return v
end

"""
    require_section_tables(cfg::AbstractDict) -> Nothing

Aborts with a `[CONFIG]` error naming the section when a section of the
schema holds a value that is no table; `labels`, an array of tables, is left
to [`checked_table_array`](@ref). [`validate_config`](@ref) and
[`tick_configuration`](@ref) apply it to a live configuration before they
read a section.
"""
function require_section_tables(cfg::AbstractDict)
    for (section, content) in cfg
        haskey(KNOWN_CONFIG_KEYS, section) || continue
        section == "labels" ||
            content isa AbstractDict ||
            config_error("[CONFIG] [$section] must be a table (got $(repr(content))).")
    end
    return nothing
end

"""
    checked_flag(v, name::String) -> Bool

Coerces a config value to `Bool` with a `[CONFIG]` error naming the key when
the TOML value is not a boolean (e.g. a quoted `"true"`).
"""
function checked_flag(v, name::String)
    v isa Bool || config_error("[CONFIG] $name must be a boolean (got $(repr(v))).")
    return v
end

"""
    config_error(msg::AbstractString)

Rejects a configuration with an `ArgumentError` carrying the `[CONFIG]`
message. The validator and the coercions reject through this function.
"""
config_error(msg::AbstractString) = throw(ArgumentError(msg))

"""
    count_text(x::Real) -> String

A count held in floating point, as text for a message: the nearest integer
for a finite `x` below `maxintfloat(Float64)` in magnitude, the default
form of the number otherwise. A count derived from a transfer rate can
exceed the integer range, where `round(Int, x)` throws.

# Examples
```jldoctest
julia> TelemetryCore.count_text(13.2), TelemetryCore.count_text(1.0e30), TelemetryCore.count_text(Inf)
("13", "1.0e30", "Inf")
```
"""
count_text(x::Real) =
    isfinite(x) && abs(x) < maxintfloat(Float64) ? string(round(Int, x)) :
    string(Float64(x))

"""
    required_value(section::AbstractDict, sec_name::String, key::String)

Fetches a required configuration key; an absent key raises a `[CONFIG]`
error naming `sec_name.key`.
"""
required_value(section::AbstractDict, sec_name::String, key::String) =
    haskey(section, key) ? section[key] :
    config_error("[CONFIG] Missing required key $sec_name.$key.")

# --- Configuration schema ---
"""
    STORAGE_CALIBRATION

Measured calibration constants of [`estimate_artifacts`](@ref): per-artifact
disk sizes [bytes], and the RAM of the replay (`bytes_replay_cell`, per
metrics row × batch membership) and of the figure stage
(`bytes_figure_stage`, `bytes_figure_row`).
"""
const STORAGE_CALIBRATION = (
    bytes_per_sample = 15.0,      # one Float32 CSV value + newline (external series)
    bytes_per_flag_sample = 4.0,  # one 0.0/1.0 CSV value + newline (synthetic flag series)
    bytes_batch_metadata = 96.0,  # metadata.json
    bytes_event_row = 64.0,       # events_tx/rx.csv row
    bytes_metrics_row = 160.0,    # mission_profile.csv row
    bytes_mask_cell = 4.0,        # mask-timeline cell (digit + separator)
    bytes_plot = 1.2e6,           # one PNG at px_per_unit = 4 (measured maximum 1.07 MB)
    bytes_plot_pdf = 100_000.0,   # vector PDF twin of one figure
    bytes_replay_cell = 12.0,     # replay RAM per (row x batch) membership
    bytes_figure_stage = 4.5e8,   # figure stage with one figure in memory (measured 3.8e8 above the pre-stage resident size)
    bytes_figure_row = 4500.0,    # plot vertices of the mission summary per metrics row (measured 3850)
    bytes_log_per_batch = 600.0,  # emitter+receiver log lines per batch
)

"""
    FigureProduct

A figure of the post-processing that a `[post_processing]` flag switches:
`flag` (the configuration key, also the stem of the figure file), `default`,
`announcement` (the console line printed before rendering), and `title`
(the subject of the failure record). [`render_figure_product`](@ref) draws
it.
"""
struct FigureProduct
    flag::Symbol
    default::Bool
    announcement::String
    title::String
end

"""
    FIGURE_PRODUCTS

The flagged figure products, in rendering order. The schema, the artifact
estimator, the post-processing and the publication export iterate this
table; a new product is one entry here and one
[`render_figure_product`](@ref) method.
"""
const FIGURE_PRODUCTS = (
    FigureProduct(
        :alert_latency,
        true,
        "Computing the alert-latency metric",
        "Alert-latency metric",
    ),
    FigureProduct(
        :delivery_delay,
        true,
        "Computing the delivery-delay metric",
        "Delivery-delay metric",
    ),
    FigureProduct(
        :state_raster,
        true,
        "Rendering the batch-state raster",
        "Batch-state raster",
    ),
)

"""
    render_figure_product(product::Val, run_dir::String, post_processing::NamedTuple, ground::NamedTuple; kwargs...) -> Union{Nothing,String}

Renders the figure product `Val(key)` for the run in `run_dir` and returns
the figure path, or `nothing` when the run holds nothing to draw. The keys
are the flags of [`FIGURE_PRODUCTS`](@ref), `:mission_summary` (the mission
and session figures), and `:publication` (the journal-width export).
`post_processing` and `ground` are the results of
[`post_processing_settings`](@ref) and [`ground_settings`](@ref). The
keywords are those of the plotting functions (`style`, `plots_dir`,
`formats`, `suffix`; `format`, `column_width_mm`, `export_dir` for
`:publication`). The methods live in the main package, in the modules that
own the figures (`MissionFigures`, `MetrologyFigures`, `Publication`); the
supervisor of the headless package calls them when that package is loaded.
"""
function render_figure_product end

# Recognized sections and keys; validate_config warns on anything else.
const KNOWN_LABEL_KEYS = ["label", "label_start_index", "label_end_index"]
const KNOWN_CONFIG_KEYS = Dict(
    "simulation" => [
        "mode",
        "speed_up",
        "start_sim_time",
        "mission_wall_seconds",
        "mission_days",
        "initial_downtime_days",
        "rng_seed",
    ],
    "storage" => ["max_storage_gb", "max_file_count", "max_ram_gb"],
    "retention" => ["enabled", "grace_hours", "high_watermark_gb", "log_rotate_mb"],
    "telemetry" => [
        "session_start",
        "onboard_capacity_days",
        "session_duration_hours",
        "max_batches_per_hour",
        "downlink_kbps",
        "onboard_data_rate_kbps",
        "bandwidth_profile",
        "max_inflight_batches",
        "min_link_factor",
        "sigmoid_steepness",
        "gaussian_sigma",
        "range_million_km",
    ],
    "physics" => [
        "data_source",
        "external_data_path",
        "external_data_columns",
        "sample_rate",
        "segment_duration_sec",
        "batch_size",
    ],
    "packet_loss" => [
        "enabled",
        "model",
        "p_loss",
        "p_good_to_bad",
        "p_bad_to_good",
        "p_loss_good",
        "p_loss_bad",
        "on_loss",
        "max_retries",
    ],
    "disruption" => ["events"],
    "dashboard" => [
        "open_live_viewer",
        "open_receiver_log",
        "open_emitter_log",
        "receiver_status_panel",
    ],
    "post_processing" => vcat(
        [
            "generate_mask_timeline",
            "alert_lookback_hours",
            "delivery_requirement_hours",
            "hdf5_export",
            "session_figures",
            "session_figures_max",
            "publication",
        ],
        [String(product.flag) for product in FIGURE_PRODUCTS],
    ),
    "events" => ["markers"],
    "ground" => ["processing_latency_hours"],
    "contacts" => [
        "seasonal_extension_hours",
        "season_period_days",
        "season_peak_day_of_year",
        "schedule_csv",
        "passes",
        "exceptions",
        "low_latency_enabled",
        "low_latency_capacity_fraction",
        "low_latency_periods",
    ],
    "provenance" => String[], # pipeline-generated; free-form by design
    "payload" => String[], # payload-exporter provenance; free-form by design
    "labels" => KNOWN_LABEL_KEYS,
    "supervision" => ["on_component_failure", "max_restarts"],
)
const FREE_FORM_SECTIONS = ("provenance", "payload")
const KNOWN_EVENT_KEYS = [
    "type",
    "label",
    "start_day",
    "duration_hours",
    "severity",
    "recovery_hours",
    "loss_multiplier",
    "affects",
]
const KNOWN_PUBLICATION_KEYS = ["enabled", "format", "column_width_mm", "export_dir"]
const KNOWN_MARKER_KEYS = [
    "time",
    "label",
    "low_latency_after_hours",
    "low_latency_duration_hours",
    "low_latency_capacity_fraction",
]
const KNOWN_CONTACT_ENTRY_KEYS = Dict(
    "passes" => ["start", "duration_hours"],
    "exceptions" => ["date", "start", "duration_hours"],
    "low_latency_periods" => ["start", "duration_hours", "capacity_fraction", "label"],
)

# The keys that hold an array of tables, as (section, key). `[[labels]]` is
# an array of tables at the top level and is not listed.
const TABLE_ARRAY_KEYS = (
    ("disruption", "events"),
    ("events", "markers"),
    ("contacts", "passes"),
    ("contacts", "exceptions"),
    ("contacts", "low_latency_periods"),
)

# --- Retired configuration keys ---
# (section, key) => (version of removal, remedy). validate_config rejects a
# live configuration that carries one, with the remedy named. The accessors
# do not: the snapshots of earlier runs still hold these keys and are read,
# not validated.
const REMOVED_CONFIG_KEYS = Dict(
    ("physics", "confusion_observation_years") => (
        "2.0.0",
        "delete the key: the synthetic payload is the binary flag series of [[events.markers]]",
    ),
    ("physics", "noise_f_min_hz") => (
        "2.0.0",
        "delete the key: the synthetic payload is the binary flag series of [[events.markers]]",
    ),
    ("post_processing", "payload_spectrum") =>
        ("2.0.0", "delete the key: the payload-spectrum figure was removed"),
    ("post_processing", "expand_to_pointwise_masks") => (
        "3.0.0",
        "delete the key: the point-wise masks were removed, RunAdapter.delivered_rows gives the delivered rows",
    ),
    ("post_processing", "target_event_rows") => (
        "3.0.0",
        "delete the key: the point-wise masks were removed, RunAdapter.delivered_rows gives the delivered rows",
    ),
    ("supervision", "watchdog_sec") =>
        ("3.0.0", "delete the key: it has had no effect since 2.8.0"),
    ("storage", "onboard_capacity_days") =>
        ("3.0.0", "move it to telemetry.onboard_capacity_days"),
    (
        ("storage", key) => (
            "3.0.0",
            "delete the key: the artifact estimate is implementation calibration, not configuration",
        ) for key in (String.(keys(STORAGE_CALIBRATION))..., "bytes_pointwise_cell")
    )...,
)

"""
    reject_removed_key(section::AbstractDict, sec_name::String, key::String)

Raises a `[CONFIG]` `ArgumentError` naming the replacement when `section`
still carries `key`, a retired configuration key
(`REMOVED_CONFIG_KEYS`); returns `nothing` otherwise. Called by
[`validate_config`](@ref).
"""
function reject_removed_key(section::AbstractDict, sec_name::String, key::String)
    haskey(section, key) || return nothing
    version, remedy = REMOVED_CONFIG_KEYS[(sec_name, key)]
    config_error("[CONFIG] $sec_name.$key was removed at $version — $remedy.")
end

# --- Configuration accessors ---
"""
    mission_wall_seconds(cfg::AbstractDict) -> Float64

Validated wall-clock mission span `simulation.mission_wall_seconds` (> 0,
below 2⁵³ ms: [`checked_span`](@ref)).

# Examples
```jldoctest
julia> TelemetryCore.mission_wall_seconds(Dict{String,Any}("simulation" => Dict{String,Any}("mission_wall_seconds" => 168.0)))
168.0
```
"""
function mission_wall_seconds(cfg::AbstractDict)
    sim = get(cfg, "simulation", Dict{String,Any}())
    raw = get(sim, "mission_wall_seconds", nothing)
    raw === nothing &&
        config_error("[CONFIG] Missing required key simulation.mission_wall_seconds.")
    v = checked_number(raw, "simulation.mission_wall_seconds"; finite = true)
    v > 0.0 ||
        config_error("[CONFIG] simulation.mission_wall_seconds must be > 0 (got $v).")
    return checked_span(v, :s, "simulation.mission_wall_seconds")
end

"""
    SIMULATION_MODES

The values of `simulation.mode`: `"wall"`, the operational mode, on the
[`TickClock`](@ref) paced against the wall clock at `speed_up` for
`mission_wall_seconds`, and `"tick"`, the analysis mode on the unpaced
logical clock spanning `mission_days`.
"""
const SIMULATION_MODES = ("wall", "tick")

"""
    simulation_mode(cfg::AbstractDict) -> String

Validated `simulation.mode`, one of [`SIMULATION_MODES`](@ref); `"wall"`
when absent.

# Examples
```jldoctest
julia> TelemetryCore.simulation_mode(Dict{String,Any}())
"wall"
```
"""
function simulation_mode(cfg::AbstractDict)
    sim = get(cfg, "simulation", Dict{String,Any}())
    mode = lowercase(checked_string(get(sim, "mode", "wall"), "simulation.mode"))
    mode in SIMULATION_MODES || config_error(
        "[CONFIG] simulation.mode must be one of \"wall\" | \"tick\" (got \"$mode\").",
    )
    return mode
end

"""
    mission_days_setting(cfg::AbstractDict) -> Float64

Validated `simulation.mission_days` (> 0, below 2⁵³ ms:
[`checked_span`](@ref)), the span of a mission in `simulation.mode = "tick"`;
missing is a configuration error naming the mode.
"""
function mission_days_setting(cfg::AbstractDict)
    sim = get(cfg, "simulation", Dict{String,Any}())
    raw = get(sim, "mission_days", nothing)
    raw === nothing && config_error(
        "[CONFIG] Missing required key simulation.mission_days (simulation.mode = \"tick\" spans mission_days of logical time).",
    )
    v = checked_number(raw, "simulation.mission_days"; finite = true)
    v > 0.0 || config_error("[CONFIG] simulation.mission_days must be > 0 (got $v).")
    return checked_span(v, :days, "simulation.mission_days")
end

"""
    tick_configuration(cfg::AbstractDict) -> Dict{String,Any}

A copy of a configuration switched to `simulation.mode = "tick"` with the
same mission span: `mission_days` set from [`mission_span_days`](@ref),
`speed_up` and `mission_wall_seconds` removed, and the console status
panel off. A wall scenario runs deterministically through it; a
configuration already in tick mode comes back unchanged. A section that is
no table is refused ([`require_section_tables`](@ref)).

# Examples
```jldoctest
julia> cfg = Dict{String,Any}("simulation" => Dict{String,Any}("speed_up" => 3600.0, "mission_wall_seconds" => 168.0, "start_sim_time" => "2035-01-01T06:00:00"));

julia> sim = TelemetryCore.tick_configuration(cfg)["simulation"];

julia> sim["mode"], sim["mission_days"], haskey(sim, "speed_up")
("tick", 7.0, false)
```
"""
function tick_configuration(cfg::AbstractDict)
    require_section_tables(cfg)
    out = deepcopy(Dict{String,Any}(cfg))
    simulation_mode(out) == "tick" && return out
    days = mission_span_days(out)
    sim = out["simulation"]
    delete!(sim, "speed_up")
    delete!(sim, "mission_wall_seconds")
    sim["mode"] = "tick"
    sim["mission_days"] = days
    if haskey(out, "dashboard") && out["dashboard"] isa AbstractDict
        out["dashboard"]["receiver_status_panel"] = false
    end
    return out
end

"""
    mission_span_days(cfg::AbstractDict) -> Float64

The mission span in days in either mode: `mission_wall_seconds × speed_up /
86 400` in wall mode, `mission_days` in tick mode. A span of 2⁵³ ms of mission
time or more, which the mission clock does not count, is a `[CONFIG]` error.
"""
function mission_span_days(cfg::AbstractDict)
    simulation_mode(cfg) == "tick" && return mission_days_setting(cfg)
    sim = get(cfg, "simulation", Dict{String,Any}())
    speed_up = checked_number(
        required_value(sim, "simulation", "speed_up"),
        "simulation.speed_up";
        finite = true,
    )
    span_sec = mission_wall_seconds(cfg) * speed_up
    abs(1000 * span_sec) < maxintfloat(Float64) || config_error(
        "[CONFIG] simulation.mission_wall_seconds × simulation.speed_up = $span_sec s of mission time is beyond the millisecond grid: a mission spans less than 2⁵³ ms (1.04·10⁸ days).",
    )
    return span_sec / 86_400.0
end

"""
    simulation_settings(cfg::AbstractDict) -> NamedTuple

Validated `[simulation]` scalars: `mode` ([`simulation_mode`](@ref)),
`start_sim_time` ([`mission_epoch`](@ref)), `mission_days`, the span in
either mode ([`mission_span_days`](@ref)), `speed_up > 0` and
`mission_wall_seconds` in wall mode (`NaN` in tick mode, where they have no
value), `initial_downtime_days ≥ 0` (default 0, below 2⁵³ ms), and the
integer `rng_seed` (default 0).
"""
function simulation_settings(cfg::AbstractDict)
    sim = get(cfg, "simulation", Dict{String,Any}())
    mode = simulation_mode(cfg)
    wall = mode == "wall"
    speed_up = NaN
    if wall
        speed_up = checked_number(
            required_value(sim, "simulation", "speed_up"),
            "simulation.speed_up";
            finite = true,
        )
        speed_up > 0.0 ||
            config_error("[CONFIG] simulation.speed_up must be > 0 (got $speed_up).")
    end
    downtime = checked_number(
        get(sim, "initial_downtime_days", 0.0),
        "simulation.initial_downtime_days";
        finite = true,
    )
    downtime >= 0.0 || config_error(
        "[CONFIG] simulation.initial_downtime_days must be ≥ 0 (got $downtime).",
    )
    checked_span(downtime, :days, "simulation.initial_downtime_days")
    seed = checked_integer(get(sim, "rng_seed", 0), "simulation.rng_seed")
    return (
        mode = mode,
        start_sim_time = mission_epoch(cfg),
        mission_days = mission_span_days(cfg),
        speed_up = Float64(speed_up),
        mission_wall_seconds = wall ? mission_wall_seconds(cfg) : NaN,
        initial_downtime_days = Float64(downtime),
        rng_seed = seed,
    )
end

# Section accessors. The validator and the run builders read a section
# through one of these; each bound and default is defined here.

"""
    telemetry_settings(cfg::AbstractDict) -> NamedTuple

Validated `[telemetry]` parameters: `session_start::Time`,
`session_duration::Second` (`session_duration_hours ∈ (0, 24]`: consecutive
daily windows do not overlap), `bandwidth_profile::String` (one
of [`BANDWIDTH_PROFILES`](@ref)), `sigmoid_steepness`, `gaussian_sigma`,
`max_batches_per_hour`, `max_inflight_batches::Int`, `min_link_factor`, and
`range_million_km ≥ 0` (spacecraft–Earth range; `0` disables the light-time
delay) with the derived `round_trip_light_time_sec = 2 · range / c`, which
lies below 2⁵³ ms.

The link capacity is given either as `max_batches_per_hour` or as the rate
pair `downlink_kbps` and `onboard_data_rate_kbps` (both > 0); the two forms
are mutually exclusive, and the pair fixes the capacity in batches per hour
through the batch content span of `[physics]`. `nominal_batch_transfer_sec`
is the transfer time of one batch at full capacity; `catch_up_ratio`
(downlink over production rate) and `onboard_data_rate_kbps` are `NaN` in
the batches-per-hour form. A transfer time that is not positive and finite,
or a rate that is not finite, is refused.

Bounds raise `[CONFIG]` errors. Absent keys take their defaults, so the
snapshot of an older run still reads; [`validate_config`](@ref) applies the
required-key policy of a live configuration.

# Examples
```jldoctest
julia> cfg = Dict{String,Any}(
           "telemetry" => Dict{String,Any}("downlink_kbps" => 230.0, "onboard_data_rate_kbps" => 75.0),
           "physics" => Dict{String,Any}(
               "data_source" => "synthetic",
               "sample_rate" => 4.0,
               "segment_duration_sec" => 60.0,
               "batch_size" => 10,
           ),
       );

julia> tel = TelemetryCore.telemetry_settings(cfg);

julia> round(tel.nominal_batch_transfer_sec; digits = 1), round(tel.max_batches_per_hour; digits = 1), round(tel.catch_up_ratio; digits = 2)
(195.7, 18.4, 3.07)

julia> tel = TelemetryCore.telemetry_settings(Dict{String,Any}("telemetry" => Dict{String,Any}("max_batches_per_hour" => 20.0)));

julia> tel.nominal_batch_transfer_sec, isnan(tel.catch_up_ratio)
(180.0, true)
```
"""
function telemetry_settings(cfg::AbstractDict)
    tel = get(cfg, "telemetry", Dict{String,Any}())
    start_raw = get(tel, "session_start", "08:00:00")
    session_start = try
        Time(start_raw)
    catch
        config_error("[CONFIG] telemetry.session_start is not a parseable time: $start_raw")
    end
    session_hours = checked_number(
        get(tel, "session_duration_hours", 8.0),
        "telemetry.session_duration_hours",
    )
    0.0 < session_hours <= 24.0 || config_error(
        "[CONFIG] telemetry.session_duration_hours must lie in (0, 24] (got $session_hours): consecutive daily windows may not overlap.",
    )
    rate_form = haskey(tel, "downlink_kbps") || haskey(tel, "onboard_data_rate_kbps")
    if rate_form
        haskey(tel, "max_batches_per_hour") && config_error(
            "[CONFIG] telemetry.max_batches_per_hour and the rate pair downlink_kbps / onboard_data_rate_kbps are mutually exclusive.",
        )
        downlink_kbps = checked_number(
            get(tel, "downlink_kbps", 0.0),
            "telemetry.downlink_kbps";
            finite = true,
        )
        downlink_kbps > 0.0 || config_error(
            "[CONFIG] telemetry.downlink_kbps must be > 0 (got $downlink_kbps).",
        )
        onboard_kbps = checked_number(
            get(tel, "onboard_data_rate_kbps", 0.0),
            "telemetry.onboard_data_rate_kbps",
        )
        onboard_kbps > 0.0 || config_error(
            "[CONFIG] telemetry.onboard_data_rate_kbps must be > 0 (got $onboard_kbps).",
        )
        physics = physics_settings(cfg)
        batch_span_sec = physics.batch_size * physics.segment_duration_sec
        nominal_batch_transfer_sec = batch_span_sec * onboard_kbps / downlink_kbps
        max_batches_per_hour = 3600.0 / nominal_batch_transfer_sec
        catch_up_ratio = downlink_kbps / onboard_kbps
        onboard_data_rate_kbps = onboard_kbps
        source = "telemetry.downlink_kbps = $downlink_kbps and telemetry.onboard_data_rate_kbps = $onboard_kbps give"
    else
        max_batches_per_hour = checked_number(
            get(tel, "max_batches_per_hour", 20.0),
            "telemetry.max_batches_per_hour";
            finite = true,
        )
        max_batches_per_hour > 0.0 || config_error(
            "[CONFIG] telemetry.max_batches_per_hour must be > 0 (got $max_batches_per_hour).",
        )
        nominal_batch_transfer_sec = 3600.0 / max_batches_per_hour
        catch_up_ratio = NaN
        onboard_data_rate_kbps = NaN
        source = "telemetry.max_batches_per_hour = $max_batches_per_hour gives"
    end
    # A ratio of the rate pair can underflow to zero or exceed the floating-
    # point range, an infinite on-board rate gives an infinite time, and a
    # max_batches_per_hour below 3600 / floatmax an infinite one.
    isfinite(nominal_batch_transfer_sec) && nominal_batch_transfer_sec > 0.0 ||
        config_error(
            "[CONFIG] $source a batch transfer time of $nominal_batch_transfer_sec s: a transfer needs a positive, finite time.",
        )
    isfinite(max_batches_per_hour) || config_error(
        "[CONFIG] $source a batch transfer time of $nominal_batch_transfer_sec s, a rate of $max_batches_per_hour batches per hour: the rate must be finite.",
    )
    bandwidth_profile =
        checked_string(get(tel, "bandwidth_profile", "sine"), "telemetry.bandwidth_profile")
    bandwidth_profile in BANDWIDTH_PROFILES || config_error(
        "[CONFIG] Unknown telemetry.bandwidth_profile = \"$bandwidth_profile\" (expected one of $(join(repr.(BANDWIDTH_PROFILES), ", "))).",
    )
    max_inflight = checked_integer(
        get(tel, "max_inflight_batches", 5),
        "telemetry.max_inflight_batches",
    )
    max_inflight >= 1 || config_error(
        "[CONFIG] telemetry.max_inflight_batches must be ≥ 1 (got $max_inflight).",
    )
    min_link_factor =
        checked_number(get(tel, "min_link_factor", 0.05), "telemetry.min_link_factor")
    0.0 <= min_link_factor < 1.0 || config_error(
        "[CONFIG] telemetry.min_link_factor = $min_link_factor outside [0, 1).",
    )
    # tanh(k·0) is NaN for an infinite k: the sigmoid profile cannot honor one.
    sigmoid_steepness = checked_number(
        get(tel, "sigmoid_steepness", 10.0),
        "telemetry.sigmoid_steepness";
        finite = bandwidth_profile == "sigmoid",
    )
    sigmoid_steepness > 0.0 || config_error(
        "[CONFIG] telemetry.sigmoid_steepness must be > 0 (got $sigmoid_steepness).",
    )
    gaussian_sigma =
        checked_number(get(tel, "gaussian_sigma", 0.15), "telemetry.gaussian_sigma")
    gaussian_sigma > 0.0 ||
        config_error("[CONFIG] telemetry.gaussian_sigma must be > 0 (got $gaussian_sigma).")
    range_million_km = checked_number(
        get(tel, "range_million_km", 0.0),
        "telemetry.range_million_km";
        finite = true,
    )
    range_million_km >= 0.0 || config_error(
        "[CONFIG] telemetry.range_million_km must be ≥ 0 (got $range_million_km).",
    )
    round_trip_sec = 2 * range_million_km * 1e9 / C_LIGHT
    1000 * round_trip_sec < maxintfloat(Float64) || config_error(
        "[CONFIG] telemetry.range_million_km = $range_million_km gives a round-trip light time of $round_trip_sec s, beyond the millisecond grid: a delay is below 2⁵³ ms (9.0·10¹² s).",
    )
    return (
        session_start = session_start,
        session_duration = Second(round(Int, session_hours * 3600)),
        bandwidth_profile = bandwidth_profile,
        sigmoid_steepness = sigmoid_steepness,
        gaussian_sigma = gaussian_sigma,
        max_batches_per_hour = max_batches_per_hour,
        nominal_batch_transfer_sec = nominal_batch_transfer_sec,
        catch_up_ratio = catch_up_ratio,
        onboard_data_rate_kbps = onboard_data_rate_kbps,
        max_inflight_batches = max_inflight,
        min_link_factor = min_link_factor,
        range_million_km = range_million_km,
        round_trip_light_time_sec = round_trip_sec,
    )
end

"""
    visibility_model(cfg::AbstractDict) -> VisibilityModel

The [`VisibilityModel`](@ref) described by `[telemetry]` and `[contacts]`,
built from [`telemetry_settings`](@ref) and [`contacts_settings`](@ref).
Low-latency periods enter only when `contacts.low_latency_enabled` is set.
"""
function visibility_model(cfg::AbstractDict)
    s = telemetry_settings(cfg)
    c = contacts_settings(cfg)
    return VisibilityModel(
        s.session_start,
        s.session_duration,
        s.bandwidth_profile,
        s.sigmoid_steepness,
        s.gaussian_sigma,
        Second(round(Int, 3600 * c.seasonal_extension_hours)),
        c.season_period_days,
        c.season_peak_day_of_year,
        c.exceptions,
        c.passes,
        c.low_latency_enabled ? c.low_latency_periods : ContactWindow[],
    )
end

"""
    capacity_balance(cfg::AbstractDict) -> NamedTuple

Capacity of one nominal pass against the daily production, from
[`telemetry_settings`](@ref), [`physics_settings`](@ref), and the pass
profile: `rate_form` (the capacity is given as the physical rate pair),
`profile_mean` ([`profile_mean`](@ref) of the pass profile), `pass_hours`
(`telemetry.session_duration_hours`), `capacity_per_pass` (batches,
`max_batches_per_hour × profile_mean × pass_hours`), and `produced_per_day`
(batches, `86 400 / (batch_size × segment_duration_sec)`). Seasonal
extensions, exceptions, and low-latency periods are not included: the
figure is the balance of the nominal daily pass.
"""
function capacity_balance(cfg::AbstractDict)
    tel = telemetry_settings(cfg)
    physics = physics_settings(cfg)
    mean = profile_mean(visibility_model(cfg))
    pass_hours = tel.session_duration.value / 3600
    return (
        rate_form = !isnan(tel.catch_up_ratio),
        profile_mean = mean,
        pass_hours = pass_hours,
        capacity_per_pass = tel.max_batches_per_hour * mean * pass_hours,
        produced_per_day = 86_400 / (physics.batch_size * physics.segment_duration_sec),
    )
end

"""
    loss_channel_settings(cfg::AbstractDict) -> NamedTuple

Validated `[packet_loss]` parameters: `enabled`, `model` (`"bernoulli"` or
`"gilbert_elliott"`, lower-cased), the five probabilities `p_loss`,
`p_good_to_bad`, `p_bad_to_good`, `p_loss_good`, `p_loss_bad` (each in
`[0, 1]`), `on_loss` (`"retransmit"` or `"drop"`), and `max_retries ≥ 0`.
Types, enumerations, and bounds are enforced also when the channel is
disabled.
"""
function loss_channel_settings(cfg::AbstractDict)
    pl = get(cfg, "packet_loss", Dict{String,Any}())
    enabled = checked_flag(get(pl, "enabled", false), "packet_loss.enabled")
    model = lowercase(checked_string(get(pl, "model", "bernoulli"), "packet_loss.model"))
    model in ("bernoulli", "gilbert_elliott") || config_error(
        "[CONFIG] Unknown packet_loss.model = \"$model\" (expected \"bernoulli\" or \"gilbert_elliott\").",
    )
    probability =
        (key, default) -> begin
            v = checked_number(get(pl, key, default), "packet_loss.$key")
            0.0 <= v <= 1.0 ||
                config_error("[CONFIG] packet_loss.$key = $v outside [0, 1].")
            v
        end
    on_loss =
        lowercase(checked_string(get(pl, "on_loss", "retransmit"), "packet_loss.on_loss"))
    on_loss in ("retransmit", "drop") || config_error(
        "[CONFIG] Unknown packet_loss.on_loss = \"$on_loss\" (expected \"retransmit\" or \"drop\").",
    )
    max_retries = checked_integer(get(pl, "max_retries", 3), "packet_loss.max_retries")
    max_retries >= 0 ||
        config_error("[CONFIG] packet_loss.max_retries must be ≥ 0 (got $max_retries).")
    return (
        enabled = enabled,
        model = model,
        p_loss = probability("p_loss", 0.05),
        p_good_to_bad = probability("p_good_to_bad", 0.0),
        p_bad_to_good = probability("p_bad_to_good", 1.0),
        p_loss_good = probability("p_loss_good", 0.0),
        p_loss_bad = probability("p_loss_bad", 0.0),
        on_loss = on_loss,
        max_retries = max_retries,
    )
end

"""
    gilbert_elliott_loss_rate(p_good_to_bad, p_bad_to_good, p_loss_good, p_loss_bad;
                              in_bad_state = false) -> Float64

Stationary loss probability of the two-state Gilbert–Elliott channel,
`π_bad·p_loss_bad + (1 − π_bad)·p_loss_good` with the stationary occupancy
`π_bad = p_good_to_bad / (p_good_to_bad + p_bad_to_good)`. A channel with
both transition probabilities zero keeps the loss probability of the state
it is in (`in_bad_state`; a channel starts in the good state).
"""
function gilbert_elliott_loss_rate(
    p_good_to_bad::Real,
    p_bad_to_good::Real,
    p_loss_good::Real,
    p_loss_bad::Real;
    in_bad_state::Bool = false,
)
    denom = p_good_to_bad + p_bad_to_good
    denom == 0 && return Float64(in_bad_state ? p_loss_bad : p_loss_good)
    pi_bad = p_good_to_bad / denom
    return Float64(pi_bad * p_loss_bad + (1 - pi_bad) * p_loss_good)
end

"""
    is_whole_milliseconds(seconds::Real) -> Bool

Whether `seconds` is a whole number of milliseconds, at least one, to within
the rounding of a decimal literal (`0.07 * 1000` is not exactly `70`). The
content clock is a `DateTime`, which resolves milliseconds.
"""
function is_whole_milliseconds(seconds::Real)
    ms = 1000 * seconds
    return ms >= 1 && isapprox(ms, round(ms); atol = 1e-6)
end

"""
    segment_period(segment_duration_sec::Real) -> Millisecond

Content span of one segment on the mission clock. `ArgumentError` unless the
duration is a whole number of milliseconds ([`is_whole_milliseconds`](@ref)).
"""
function segment_period(segment_duration_sec::Real)
    is_whole_milliseconds(segment_duration_sec) || throw(
        ArgumentError(
            "segment_duration_sec must be a whole number of milliseconds (got $segment_duration_sec).",
        ),
    )
    return Millisecond(round(Int, 1000 * segment_duration_sec))
end

"""
    samples_per_segment(sample_rate, segment_duration_sec) -> Int

Number of samples in one segment, `sample_rate × segment_duration_sec`
rounded to the nearest integer. `ArgumentError` when the product is below
one: the sample period would exceed the segment.
"""
function samples_per_segment(sample_rate::Real, segment_duration_sec::Real)
    product = sample_rate * segment_duration_sec
    product >= 1 || throw(
        ArgumentError(
            "sample_rate × segment_duration_sec must be ≥ 1 sample per segment (got $product).",
        ),
    )
    return round(Int, product)
end

"""
    points_per_batch(physics) -> Int

Payload rows of one batch,
`samples_per_segment(sample_rate, segment_duration_sec) · batch_size`, from
the `[physics]` settings ([`physics_settings`](@ref)) or any object with
those three fields. The descriptor, the hole feed, the gap table and the
run adapter use it.
"""
points_per_batch(physics) =
    samples_per_segment(physics.sample_rate, physics.segment_duration_sec) *
    physics.batch_size

"""
    physics_settings(cfg::AbstractDict) -> NamedTuple

Validated `[physics]` parameters: `data_source` (`"synthetic"` or
`"external"`), `external_data_path` (as configured; consumers resolve it
against the package root), `external_data_columns`, `sample_rate > 0`,
`segment_duration_sec > 0` and a whole number of milliseconds (the
resolution of the content clock), and `batch_size ≥ 1`, with at least one
sample per segment. A batch spans less than 2⁵³ ms. The four core keys are
required.

`external_data_columns` lists unique, non-empty column names of the
external file, ingested in that order, and is rejected with the synthetic
source; left empty, the `Amplitude` column is ingested, or else the first
column, under the name `Amplitude`.

Retired keys and the existence of the external file are checked by
[`validate_config`](@ref) only: post-processing reads the snapshot of a
finished run after a key was retired or the input file removed.
"""
function physics_settings(cfg::AbstractDict)
    phy = get(cfg, "physics", Dict{String,Any}())
    sample_rate = checked_number(
        required_value(phy, "physics", "sample_rate"),
        "physics.sample_rate";
        finite = true,
    )
    sample_rate > 0.0 ||
        config_error("[CONFIG] physics.sample_rate must be > 0 (got $sample_rate).")
    segment_duration = checked_number(
        required_value(phy, "physics", "segment_duration_sec"),
        "physics.segment_duration_sec";
        finite = true,
    )
    segment_duration > 0.0 || config_error(
        "[CONFIG] physics.segment_duration_sec must be > 0 (got $segment_duration).",
    )
    is_whole_milliseconds(segment_duration) || config_error(
        "[CONFIG] physics.segment_duration_sec must be a whole number of milliseconds (got $segment_duration).",
    )
    batch_size =
        checked_integer(required_value(phy, "physics", "batch_size"), "physics.batch_size")
    batch_size >= 1 ||
        config_error("[CONFIG] physics.batch_size must be ≥ 1 (got $batch_size).")
    n_samples = sample_rate * segment_duration
    n_samples >= 1.0 || config_error(
        "[CONFIG] sample_rate × segment_duration_sec = $n_samples < 1: a segment must hold at least one sample.",
    )
    # The span of a batch on the mission clock is counted in milliseconds.
    batch_span_sec = batch_size * segment_duration
    abs(1000 * batch_span_sec) < maxintfloat(Float64) || config_error(
        "[CONFIG] physics.batch_size × physics.segment_duration_sec = $batch_span_sec s is beyond the millisecond grid: a batch spans less than 2⁵³ ms (9.0·10¹² s).",
    )
    data_source =
        checked_string(required_value(phy, "physics", "data_source"), "physics.data_source")
    data_source in ("synthetic", "external") || config_error(
        "[CONFIG] Unknown physics.data_source = \"$data_source\" (expected \"synthetic\" or \"external\").",
    )
    external_data_path =
        checked_string(get(phy, "external_data_path", ""), "physics.external_data_path")
    raw_columns = get(phy, "external_data_columns", Any[])
    raw_columns isa AbstractVector || config_error(
        "[CONFIG] physics.external_data_columns must be a list of column names.",
    )
    external_data_columns = String[]
    for (i, value) in enumerate(raw_columns)
        column = checked_string(value, "physics.external_data_columns[$i]")
        isempty(column) &&
            config_error("[CONFIG] physics.external_data_columns[$i] must not be empty.")
        push!(external_data_columns, column)
    end
    allunique(external_data_columns) || config_error(
        "[CONFIG] physics.external_data_columns must be unique (got $external_data_columns).",
    )
    data_source == "synthetic" &&
        !isempty(external_data_columns) &&
        config_error(
            "[CONFIG] physics.external_data_columns applies to data_source = \"external\" only.",
        )
    return (
        data_source = data_source,
        external_data_path = external_data_path,
        external_data_columns = external_data_columns,
        sample_rate = sample_rate,
        segment_duration_sec = segment_duration,
        batch_size = batch_size,
    )
end

"""
    EventMarker

One `[[events.markers]]` entry: the mission instant `time` of an event of
interest (a transient, a glitch), its `label`, and an optional triggered
low-latency period — `low_latency_after_hours` after the marker, lasting
`low_latency_duration_hours` (`0` = none) at `low_latency_capacity_fraction`
of peak capacity (`NaN` = the `[contacts]` default). `EventMarker(time,
label)` builds a marker without a triggered period.
"""
struct EventMarker
    time::DateTime
    label::String
    low_latency_after_hours::Float64
    low_latency_duration_hours::Float64
    low_latency_capacity_fraction::Float64
end

EventMarker(time::DateTime, label::String) = EventMarker(time, label, 0.0, 0.0, NaN)

"""
    event_marker_settings(cfg::AbstractDict) -> Vector{EventMarker}

Validated `[[events.markers]]` entries sorted by time: `time` (datetime,
required), `label` (default `marker <i>`), `low_latency_after_hours ≥ 0`,
`low_latency_duration_hours ≥ 0`, and `low_latency_capacity_fraction ∈
(0, 1]` when given. A triggered period lasts at least 1 ms, rounded to the
millisecond; its duration and its delay lie below 2⁵³ ms
([`hours_period`](@ref)). Labels must be unique. A malformed marker raises a
`[CONFIG]` error.
"""
function event_marker_settings(cfg::AbstractDict)
    markers = EventMarker[]
    for (i, e) in enumerate(get(get(cfg, "events", Dict{String,Any}()), "markers", Any[]))
        e isa AbstractDict ||
            config_error("[CONFIG] events.markers[$i] must be a table of marker keys.")
        time = parsed_datetime(get(e, "time", nothing), "events.markers[$i].time")
        label = checked_string(get(e, "label", "marker $i"), "events.markers[$i].label")
        duration = checked_number(
            get(e, "low_latency_duration_hours", 0.0),
            "events.markers[$i].low_latency_duration_hours";
            finite = true,
        )
        duration >= 0.0 || config_error(
            "[CONFIG] events.markers[$i].low_latency_duration_hours must be ≥ 0 (got $duration).",
        )
        # A duration beyond the millisecond grid is refused here, where the
        # entry is known by its index.
        hours_period(
            duration,
            "events.markers[$i].low_latency_duration_hours";
            positive = duration > 0.0,
        )
        # The delay places the triggered period; without one it is not read.
        after = checked_number(
            get(e, "low_latency_after_hours", 0.0),
            "events.markers[$i].low_latency_after_hours";
            finite = duration > 0.0,
        )
        after >= 0.0 || config_error(
            "[CONFIG] events.markers[$i].low_latency_after_hours must be ≥ 0 (got $after).",
        )
        duration > 0.0 && hours_period(after, "events.markers[$i].low_latency_after_hours")
        fraction = NaN
        if haskey(e, "low_latency_capacity_fraction")
            fraction = checked_number(
                e["low_latency_capacity_fraction"],
                "events.markers[$i].low_latency_capacity_fraction",
            )
            0.0 < fraction <= 1.0 || config_error(
                "[CONFIG] events.markers[$i].low_latency_capacity_fraction must lie in (0, 1] (got $fraction).",
            )
        end
        push!(markers, EventMarker(time, label, after, duration, fraction))
    end
    labels = [m.label for m in markers]
    allunique(labels) ||
        config_error("[CONFIG] events.markers labels must be unique (got $labels).")
    return sort!(markers; by = m -> m.time)
end

"""
    LabelSpan

A labeled span of payload rows declared by the scenario (`[[labels]]`):
its `label` and the inclusive payload rows `row_first … row_last`. A span
with `row_first > row_last` is empty (an event without labeled samples)
and is dropped from the label-span table.
"""
struct LabelSpan
    label::String
    row_first::Int
    row_last::Int
end

"""
    label_settings(cfg::AbstractDict) -> Vector{LabelSpan}

Validated `[[labels]]` entries in file order: `label` (default
`label <i>`), `label_start_index` and `label_end_index` (integers ≥ 1,
both required). A malformed entry raises a `[CONFIG]` error.
"""
function label_settings(cfg::AbstractDict)
    spans = LabelSpan[]
    for (i, e) in enumerate(get(cfg, "labels", Any[]))
        e isa AbstractDict ||
            config_error("[CONFIG] labels[$i] must be a table of label keys.")
        label = checked_string(get(e, "label", "label $i"), "labels[$i].label")
        rows = Int[]
        for key in ("label_start_index", "label_end_index")
            haskey(e, key) || config_error("[CONFIG] labels[$i].$key is required.")
            v = checked_integer(e[key], "labels[$i].$key")
            v >= 1 || config_error("[CONFIG] labels[$i].$key must be ≥ 1 (got $v).")
            push!(rows, v)
        end
        push!(spans, LabelSpan(label, rows[1], rows[2]))
    end
    return spans
end

"""
    ground_settings(cfg::AbstractDict) -> NamedTuple

Validated `[ground]` section: `processing_latency_hours ≥ 0` (default 1,
the low-latency alert pipeline budget added to every alert latency).
"""
function ground_settings(cfg::AbstractDict)
    g = get(cfg, "ground", Dict{String,Any}())
    processing = checked_number(
        get(g, "processing_latency_hours", 1.0),
        "ground.processing_latency_hours",
    )
    processing >= 0.0 || config_error(
        "[CONFIG] ground.processing_latency_hours must be ≥ 0 (got $processing).",
    )
    return (processing_latency_hours = processing,)
end

"""
    publication_settings(cfg::AbstractDict) -> NamedTuple

Validated `[post_processing.publication]`: `enabled` (default `false`),
`format` (`"pdf"` | `"svg"`, default `"pdf"`), `column_width_mm ∈ [100, 400]`
(default 178; the standard layout is scaled as a whole to this printed
width, `PlotTheme.style_for_width`), and `export_dir` (default `""` =
`<run_dir>/publication`; relative paths resolve against the current
directory). Unrecognized keys warn.
"""
function publication_settings(cfg::AbstractDict)
    pub = get(
        get(cfg, "post_processing", Dict{String,Any}()),
        "publication",
        Dict{String,Any}(),
    )
    pub isa AbstractDict ||
        config_error("[CONFIG] post_processing.publication must be a table of keys.")
    for key in keys(pub)
        key in KNOWN_PUBLICATION_KEYS ||
            @warn "[CONFIG] Unrecognized key post_processing.publication.$key — ignored."
    end
    enabled =
        checked_flag(get(pub, "enabled", false), "post_processing.publication.enabled")
    format = checked_string(get(pub, "format", "pdf"), "post_processing.publication.format")
    format in ("pdf", "svg") || config_error(
        "[CONFIG] post_processing.publication.format must be \"pdf\" or \"svg\" (got \"$format\").",
    )
    width = checked_number(
        get(pub, "column_width_mm", 178.0),
        "post_processing.publication.column_width_mm",
    )
    100.0 <= width <= 400.0 || config_error(
        "[CONFIG] post_processing.publication.column_width_mm must lie in [100, 400] (got $width).",
    )
    export_dir =
        checked_string(get(pub, "export_dir", ""), "post_processing.publication.export_dir")
    return (
        enabled = enabled,
        format = format,
        column_width_mm = width,
        export_dir = export_dir,
    )
end

"""
    post_processing_settings(cfg::AbstractDict) -> NamedTuple

Validated `[post_processing]` section: `generate_mask_timeline` (default
`true`), `alert_lookback_hours > 0`
(72), `delivery_requirement_hours > 0` (24), both below 2⁵³ ms, `hdf5_export`
(`false`),
`session_figures` (`true`, the per-contact session figures),
`session_figures_max ≥ 0` (0; the cap on their number, 0 for no cap), and
`figures`, a `NamedTuple` of booleans keyed by the flags of
[`FIGURE_PRODUCTS`](@ref) with their defaults;
`[post_processing.publication]` is read by [`publication_settings`](@ref).

# Examples
```jldoctest
julia> pp = TelemetryCore.post_processing_settings(Dict{String,Any}());

julia> pp.generate_mask_timeline, pp.hdf5_export, pp.alert_lookback_hours
(true, false, 72.0)

julia> pp.figures
(alert_latency = true, delivery_delay = true, state_raster = true)
```
"""
function post_processing_settings(cfg::AbstractDict)
    pp = get(cfg, "post_processing", Dict{String,Any}())
    flag(key, default) = checked_flag(get(pp, key, default), "post_processing.$key")
    function positive(key, default)
        v = checked_number(get(pp, key, default), "post_processing.$key"; finite = true)
        v > 0.0 || config_error("[CONFIG] post_processing.$key must be > 0 (got $v).")
        return checked_span(v, :h, "post_processing.$key")
    end
    flags = map(product -> product.flag, FIGURE_PRODUCTS)
    session_figures_max = checked_integer(
        get(pp, "session_figures_max", 0),
        "post_processing.session_figures_max",
    )
    session_figures_max >= 0 || config_error(
        "[CONFIG] post_processing.session_figures_max must be >= 0 (got $session_figures_max).",
    )
    return (
        generate_mask_timeline = flag("generate_mask_timeline", true),
        alert_lookback_hours = positive("alert_lookback_hours", 72.0),
        delivery_requirement_hours = positive("delivery_requirement_hours", 24.0),
        hdf5_export = flag("hdf5_export", false),
        session_figures = flag("session_figures", true),
        session_figures_max = session_figures_max,
        figures = NamedTuple{flags}(
            map(product -> flag(String(product.flag), product.default), FIGURE_PRODUCTS),
        ),
    )
end

"""
    dashboard_settings(cfg::AbstractDict) -> NamedTuple

Validated `[dashboard]` flags, each a boolean: `open_live_viewer`,
`open_receiver_log`, and `open_emitter_log` (the terminals the dashboard
launcher opens; default `true`) and `receiver_status_panel` (the receiver's
in-console status panel; default `false`). A non-boolean value is rejected
with a `[CONFIG]` error.

# Examples
```jldoctest
julia> TelemetryCore.dashboard_settings(Dict{String,Any}()).receiver_status_panel
false
```
"""
function dashboard_settings(cfg::AbstractDict)
    db = get(cfg, "dashboard", Dict{String,Any}())
    flag(key, default) = checked_flag(get(db, key, default), "dashboard.$key")
    return (
        open_live_viewer = flag("open_live_viewer", true),
        open_receiver_log = flag("open_receiver_log", true),
        open_emitter_log = flag("open_emitter_log", true),
        receiver_status_panel = flag("receiver_status_panel", false),
    )
end

# --- Payload grid ---
"""
    payload_row_time(origin::DateTime, sample_rate::Real, row::Integer) -> DateTime

The mission instant of payload row `row`: `origin + (row − 1) / sample_rate`
on the millisecond grid. The offset is taken in floating point: as an
integer, a thousand times the row wraps from 9.2·10¹⁵ rows on.
"""
payload_row_time(origin::DateTime, sample_rate::Real, row::Integer) =
    origin + Millisecond(round(Int, 1000.0 * (row - 1) / sample_rate))

"""
    payload_time_row(origin::DateTime, sample_rate::Real, t::DateTime) -> Int

The payload row at the mission instant `t`, the inverse of
[`payload_row_time`](@ref).
"""
payload_time_row(origin::DateTime, sample_rate::Real, t::DateTime) =
    round(Int, Dates.value(t - origin) * sample_rate / 1000) + 1

"""
    mission_epoch(cfg::AbstractDict) -> DateTime

The mission epoch `simulation.start_sim_time` of a configuration.
"""
mission_epoch(cfg::AbstractDict) = parsed_datetime(
    required_value(
        get(cfg, "simulation", Dict{String,Any}()),
        "simulation",
        "start_sim_time",
    ),
    "simulation.start_sim_time",
)

"""
    mission_end(cfg::AbstractDict) -> DateTime

The nominal end of the mission, `mission_epoch(cfg)` plus
[`mission_span_days`](@ref) rounded to the millisecond; the gap table closes
a generation gap still open at the end of the run at this instant.
"""
mission_end(cfg::AbstractDict) =
    mission_epoch(cfg) + Millisecond(round(Int, mission_span_days(cfg) * MS_PER_DAY))

"""
    payload_origin(cfg::AbstractDict) -> DateTime

The content instant of payload row 1: `provenance.payload_origin` of a run
snapshot when present, otherwise `mission_epoch(cfg)` less
`simulation.initial_downtime_days` (clamped at zero days), the rule of
`Emitter.instrument_epoch`.
"""
function payload_origin(cfg::AbstractDict)
    provenance = get(cfg, "provenance", Dict{String,Any}())
    haskey(provenance, "payload_origin") && return DateTime(provenance["payload_origin"])
    return configured_payload_origin(cfg)
end

"""
    configured_payload_origin(cfg::AbstractDict) -> DateTime

The payload origin that `simulation.start_sim_time` and
`simulation.initial_downtime_days` give, whatever `[provenance]` holds: the
origin a run started from this configuration has, since its plan computes it
anew and replaces that section.
"""
function configured_payload_origin(cfg::AbstractDict)
    sim = simulation_settings(cfg)
    return sim.start_sim_time -
           Millisecond(max(0, round(Int, sim.initial_downtime_days * MS_PER_DAY)))
end

"""
    batch_markers(markers::Vector{EventMarker}, epoch::DateTime, stop::DateTime) -> Vector{EventMarker}

The markers whose instant lies in the content span `[epoch, stop)` of a
batch.
"""
function batch_markers(markers::Vector{EventMarker}, epoch::DateTime, stop::DateTime)
    return filter(m -> epoch <= m.time < stop, markers)
end

"""
    save_markers(run_dir::String, markers::Vector{EventMarker};
                 origin = nothing, sample_rate = 0.0)

Writes the run's event instants to `<run_dir>/markers.csv` (`SimTime,
Label, PayloadRow`). `PayloadRow`, the payload row of the marker's instant,
is written when `origin` is given and `sample_rate > 0`. Nothing is written
when there are no markers.
"""
function save_markers(
    run_dir::String,
    markers::Vector{EventMarker};
    origin::Union{DateTime,Nothing} = nothing,
    sample_rate::Real = 0.0,
)
    isempty(markers) && return nothing
    df = DataFrame(SimTime = [m.time for m in markers], Label = [m.label for m in markers])
    if origin !== nothing && sample_rate > 0
        df.PayloadRow = [payload_time_row(origin, sample_rate, m.time) for m in markers]
    end
    safe_csv_write(joinpath(run_dir, "markers.csv"), df)
    return nothing
end

"""
    DESCRIPTOR_PRODUCTS

The tabular products [`write_run_descriptor`](@ref) lists with their size
and SHA-256, those present in the run directory.
"""
const DESCRIPTOR_PRODUCTS = (
    "events_tx.csv",
    "events_rx.csv",
    "holes.csv",
    "mission_profile.csv",
    "markers.csv",
    "label_spans.csv",
    "component_events.csv",
    "delivery_delay.csv",
    "alert_latency.csv",
    "alert_latency_markers.csv",
    "masks/gaps.csv",
    "masks/batch_epochs.csv",
    "masks/telemetry_mask_timeline.csv",
)

"""
    write_run_descriptor(run_dir::String) -> String

Writes `<run_dir>/descriptor.toml`, the run's identity for a downstream
collection to copy verbatim, and returns its path. Fields: `schema`,
`run_id`, the producer's `package_version` and source identity
(`identity_source`, `git_commit`, `git_tree_sha1`, `git_dirty`, `repo_url`,
`repo_rev`; [`source_identity`](@ref)) and `reader_tree_sha1`, `config_sha256`, the clock `mode`,
`mission_days`, `start_sim_time`, `payload_origin`, `rng_seed`, the payload
geometry (`sample_rate`, `segment_duration_sec`, `batch_size`,
`points_per_batch`), `payload_columns` (those stamped into the provenance
of an external run, else `["Amplitude"]`), `external_data_sha256` and
`external_data_rows` when recorded, `written_at`, and under `[products]`
the size and SHA-256 of every table of [`DESCRIPTOR_PRODUCTS`](@ref)
present. The source-identity fields added in 2.6.1 are empty for an
earlier run.

Written last among the post-processing products, so the hashes are final.
The file is written as `descriptor.toml.partial` and renamed into place, an
existing descriptor being rotated first ([`backup_existing`](@ref)), so a
reader finds the whole descriptor or none.
"""
function write_run_descriptor(run_dir::String)
    cfg = load_run_config(run_dir)
    sim = get(cfg, "simulation", Dict{String,Any}())
    provenance = get(cfg, "provenance", Dict{String,Any}())
    platform = get(provenance, "platform", Dict{String,Any}())
    physics = physics_settings(cfg)
    descriptor = Dict{String,Any}(
        "schema" => "deepspacetelemetry-run/2",
        "run_id" => basename(run_dir),
        "package_version" => String(get(platform, "package_version", "")),
        "identity_source" => String(get(platform, "identity_source", "")),
        "git_commit" => String(get(platform, "git_commit", "")),
        "git_tree_sha1" => String(get(platform, "git_tree_sha1", "")),
        "git_dirty" => Bool(get(platform, "git_dirty", false)),
        "repo_url" => String(get(platform, "repo_url", "")),
        "repo_rev" => String(get(platform, "repo_rev", "")),
        "reader_tree_sha1" => String(get(platform, "reader_tree_sha1", "")),
        "config_sha256" => String(get(provenance, "config_sha256", "")),
        "mode" => simulation_mode(cfg),
        "mission_days" => mission_span_days(cfg),
        "start_sim_time" => string(get(sim, "start_sim_time", "")),
        "payload_origin" => string(get(provenance, "payload_origin", "")),
        "rng_seed" => Int(get(sim, "rng_seed", 0)),
        "sample_rate" => physics.sample_rate,
        "segment_duration_sec" => physics.segment_duration_sec,
        "batch_size" => physics.batch_size,
        "points_per_batch" => points_per_batch(physics),
        "written_at" => string(now()),
    )
    for key in ("external_data_sha256", "external_data_rows")
        haskey(provenance, key) && (descriptor[key] = provenance[key])
    end
    columns =
        physics.data_source == "external" ?
        Vector{String}(get(provenance, "external_data_columns", [PAYLOAD_COLUMN_DEFAULT])) :
        [PAYLOAD_COLUMN_DEFAULT]
    descriptor["payload_columns"] = columns
    products = Dict{String,Any}()
    for rel in DESCRIPTOR_PRODUCTS
        path = joinpath(run_dir, split(rel, '/')...)
        isfile(path) || continue
        products[rel] = Dict{String,Any}(
            "bytes" => filesize(path),
            "sha256" => bytes2hex(open(sha256, path)),
        )
    end
    descriptor["products"] = products
    path = joinpath(run_dir, "descriptor.toml")
    staging = path * ".partial"
    open(staging, "w") do io
        TOML.print(io, descriptor)
    end
    backup_existing(path)
    mv(staging, path)
    return path
end

"""
    load_markers(run_dir::String) -> Vector{EventMarker}

The markers recorded in `<run_dir>/markers.csv` (empty when absent), as
plain [`EventMarker`](@ref)s without triggered periods.
"""
function load_markers(run_dir::String)
    path = joinpath(run_dir, "markers.csv")
    isfile(path) || return EventMarker[]
    df = read_table(path)
    return [EventMarker(DateTime(r.SimTime), String(r.Label)) for r in eachrow(df)]
end

"""
    supervision_settings(cfg::AbstractDict) -> NamedTuple

Validated `[supervision]` parameters: `on_component_failure` (`"abort"`,
`"continue"`, or `"restart"`, lower-cased; default `"abort"`),
and `max_restarts ≥ 0` (default 3).
"""
function supervision_settings(cfg::AbstractDict)
    sup = get(cfg, "supervision", Dict{String,Any}())
    policy = lowercase(
        checked_string(
            get(sup, "on_component_failure", "abort"),
            "supervision.on_component_failure",
        ),
    )
    policy in ("abort", "continue", "restart") || config_error(
        "[CONFIG] Unknown supervision.on_component_failure = \"$policy\" (expected \"abort\", \"continue\", or \"restart\").",
    )
    max_restarts = checked_integer(get(sup, "max_restarts", 3), "supervision.max_restarts")
    max_restarts >= 0 ||
        config_error("[CONFIG] supervision.max_restarts must be ≥ 0 (got $max_restarts).")
    return (on_component_failure = policy, max_restarts = max_restarts)
end

"""
    DisruptionEventSettings

One validated `[[disruption.events]]` entry as returned by
[`disruption_event_settings`](@ref).
"""
const DisruptionEventSettings = NamedTuple{
    (
        :type,
        :label,
        :start_day,
        :duration_hours,
        :recovery_hours,
        :severity,
        :loss_multiplier,
        :affects,
    ),
    Tuple{String,String,Float64,Float64,Float64,Float64,Float64,String},
}

"""
    disruption_event_settings(cfg::AbstractDict) -> Vector{DisruptionEventSettings}

Validated `[[disruption.events]]` entries in file order: `type`, `label`,
`start_day ≥ 0` (required), `duration_hours > 0`, `recovery_hours ≥ 0`,
`severity ∈ [0, 1]`, `loss_multiplier`, and `affects` — `"link"` (the
default: a capacity and loss disruption) or `"generation"` (a scheduled
gap in data production of `duration_hours`; severity, recovery, and loss
keys are ignored). `type = "antenna_repointing"` defaults to
`"generation"`. The onset, the duration and, for a link event, the recovery
lie below 2⁵³ ms ([`checked_span`](@ref)). A malformed event raises a
`[CONFIG]` error.
"""
function disruption_event_settings(cfg::AbstractDict)
    d = get(cfg, "disruption", Dict{String,Any}())
    events = DisruptionEventSettings[]
    for (i, e) in enumerate(get(d, "events", Any[]))
        e isa AbstractDict ||
            config_error("[CONFIG] disruption.events[$i] must be a table of event keys.")
        start_day = checked_number(
            get(e, "start_day", -1.0),
            "disruption.events[$i].start_day";
            finite = true,
        )
        start_day >= 0.0 || config_error(
            "[CONFIG] disruption.events[$i].start_day must be ≥ 0 (got $start_day).",
        )
        checked_span(start_day, :days, "disruption.events[$i].start_day")
        duration_hours = checked_number(
            get(e, "duration_hours", 24.0),
            "disruption.events[$i].duration_hours";
            finite = true,
        )
        duration_hours > 0.0 || config_error(
            "[CONFIG] disruption.events[$i].duration_hours must be > 0 (got $duration_hours).",
        )
        checked_span(duration_hours, :h, "disruption.events[$i].duration_hours")
        type =
            checked_string(get(e, "type", "link_disruption"), "disruption.events[$i].type")
        affects = checked_string(
            get(e, "affects", type == "antenna_repointing" ? "generation" : "link"),
            "disruption.events[$i].affects",
        )
        affects in ("link", "generation") || config_error(
            "[CONFIG] disruption.events[$i].affects must be \"link\" or \"generation\" (got \"$affects\").",
        )
        # A gap in generation has no recovery ramp, and the key is not read.
        recovery_hours = checked_number(
            get(e, "recovery_hours", 0.0),
            "disruption.events[$i].recovery_hours";
            finite = affects == "link",
        )
        recovery_hours >= 0.0 || config_error(
            "[CONFIG] disruption.events[$i].recovery_hours must be ≥ 0 (got $recovery_hours).",
        )
        # The ramp of a link event is placed on the mission clock.
        affects == "link" &&
            checked_span(recovery_hours, :h, "disruption.events[$i].recovery_hours")
        severity = checked_number(get(e, "severity", 1.0), "disruption.events[$i].severity")
        0.0 <= severity <= 1.0 || config_error(
            "[CONFIG] disruption.events[$i].severity = $severity outside [0, 1].",
        )
        loss_multiplier = checked_number(
            get(e, "loss_multiplier", 1.0),
            "disruption.events[$i].loss_multiplier",
        )
        push!(
            events,
            (
                type = type,
                label = checked_string(get(e, "label", ""), "disruption.events[$i].label"),
                start_day = start_day,
                duration_hours = duration_hours,
                recovery_hours = recovery_hours,
                severity = severity,
                loss_multiplier = loss_multiplier,
                affects = affects,
            ),
        )
    end
    return events
end

# The section holding onboard_capacity_days: [telemetry] since 2.11, [storage]
# in the snapshots of earlier runs; an error when both hold it.
function onboard_capacity_section(cfg::AbstractDict)
    has(section) = haskey(get(cfg, section, Dict{String,Any}()), "onboard_capacity_days")
    has("telemetry") &&
        has("storage") &&
        config_error(
            "[CONFIG] onboard_capacity_days is given in both [telemetry] and [storage]; keep telemetry.onboard_capacity_days.",
        )
    return has("storage") ? "storage" : "telemetry"
end

"""
    onboard_capacity(cfg::AbstractDict) -> NamedTuple

The on-board recorder ceiling from `telemetry.onboard_capacity_days > 0`
(`storage.onboard_capacity_days` in a snapshot written before 2.11):
`days`; `batches`, the production over that span in whole batches (at least
one), which the emitter enforces; and `gigabit`, the physical volume when
the link is given as a rate pair, else `NaN`. The default of 14 days is the
autonomy without ground contact of the Definition Study Report (Colpi et al.
2024, [doi:10.48550/arXiv.2402.07571](https://doi.org/10.48550/arXiv.2402.07571)).
A capacity of 2⁵³ batches or more, which the count does not hold, is a
`[CONFIG]` error.
"""
function onboard_capacity(cfg::AbstractDict)
    section = onboard_capacity_section(cfg)
    key = "$section.onboard_capacity_days"
    days = checked_number(
        get(get(cfg, section, Dict{String,Any}()), "onboard_capacity_days", 14.0),
        key;
        finite = true,
    )
    days > 0.0 || config_error("[CONFIG] $key must be > 0 (got $days).")
    physics = physics_settings(cfg)
    span_sec = physics.batch_size * physics.segment_duration_sec
    # The capacity is enforced as a count of batches and is not placed on
    # the mission clock.
    produced = days * 86_400 / span_sec
    produced < maxintfloat(Float64) || config_error(
        "[CONFIG] $key = $days days is the production of $produced batches of $span_sec s: the recorder capacity is counted in batches, fewer than 2⁵³.",
    )
    tel = telemetry_settings(cfg)
    return (
        days = days,
        batches = max(1, floor(Int, produced)),
        gigabit = days * 86_400 * tel.onboard_data_rate_kbps / 1e6,
    )
end

"""
    open_recorder_gap_start(run_dir::String) -> Union{DateTime,Nothing}

The `SimTime` of the `RECORDER` `gap_start` row of `events_tx.csv` not yet
matched by a `gap_end`, or `nothing` when no recorder gap is open. A
re-entering emitter closes that gap at its first finalization that finds
room; the declared-hole feed declares the hole from this start.
"""
function open_recorder_gap_start(run_dir::String)
    path = joinpath(run_dir, "events_tx.csv")
    isfile(path) || return nothing
    df = read_table(path)
    isempty(df) && return nothing
    start::Union{DateTime,Nothing} = nothing
    for r in eachrow(df)
        String(r.Batch) == "RECORDER" || continue
        if r.Event == "gap_start"
            start = DateTime(r.SimTime)
        elseif r.Event == "gap_end"
            start = nothing
        end
    end
    return start
end

"""
    open_recorder_gap(run_dir::String) -> Bool

Whether the last recorder-overflow gap in `events_tx.csv` (rows with
Batch = `RECORDER`) is still open — a `gap_start` without its `gap_end` —
so a re-attaching emitter closes it when the buffer has room again.
"""
open_recorder_gap(run_dir::String) = open_recorder_gap_start(run_dir) !== nothing

"""
    ContactWindow

One ground-contact interval on the mission timeline: `start` and `stop`
(`DateTime`), the link `capacity` relative to peak (`1.0` for a nominal
pass; the station-availability fraction of a low-latency period), the
`low_latency` flag, and a free-text `label` (empty for nominal passes).
The window is half-open, `[start, stop)`. `ContactWindow(start, stop)`
builds a nominal pass.
"""
struct ContactWindow
    start::DateTime
    stop::DateTime
    capacity::Float64
    low_latency::Bool
    label::String
end

ContactWindow(start::DateTime, stop::DateTime) = ContactWindow(start, stop, 1.0, false, "")

"""
    ContactsSettings

Validated `[contacts]` section as returned by [`contacts_settings`](@ref).
"""
const ContactsSettings = NamedTuple{
    (
        :seasonal_extension_hours,
        :season_period_days,
        :season_peak_day_of_year,
        :schedule_csv,
        :passes,
        :exceptions,
        :low_latency_enabled,
        :low_latency_capacity_fraction,
        :low_latency_periods,
    ),
    Tuple{
        Float64,
        Float64,
        Float64,
        String,
        Vector{ContactWindow},
        Dict{Date,Tuple{Time,Second}},
        Bool,
        Float64,
        Vector{ContactWindow},
    },
}

"""
    parsed_datetime(v, name::String) -> DateTime

Coerces a config value to `DateTime`: TOML local datetimes and dates arrive
already parsed, strings are read as ISO-8601; anything else is rejected
with a `[CONFIG]` error naming `name`. So is an instant outside the years
0000 to 9999, which a string can hold: the spans of the configuration, each
below 2⁵³ ms, are added to these instants, and the sum stays within the
range of `DateTime` for them. The year of a string is also judged as
written: one with a sign, or of more than four digits, is refused, since a
year of nine digits can pass the range of `DateTime` and come back as one of
four. A year alone, or a year and a month, is read as the parser reads it.
"""
function parsed_datetime(v, name::String)
    instant = if v isa DateTime
        v
    elseif v isa Date
        DateTime(v)
    else
        v isa AbstractString || config_error(
            "[CONFIG] $name must be an ISO-8601 datetime (got $(repr(v))).",
        )
        try
            DateTime(v)
        catch
            config_error("[CONFIG] $name is not a parseable ISO-8601 datetime: $v")
        end
    end
    0 <= Dates.year(instant) <= 9999 ||
        config_error("[CONFIG] $name = $v lies outside the years 0000 to 9999.")
    (v isa AbstractString && !occursin(r"^[0-9]{1,4}(?![0-9])", v)) && config_error(
        "[CONFIG] $name = $v writes its year with a sign or with more than four digits: an instant lies within the years 0000 to 9999, written with four digits at most.",
    )
    return instant
end

"""
    parsed_date(v, name::String) -> Date

Coerces a config value to `Date` (TOML local date, datetime, or ISO-8601
string) with a `[CONFIG]` error naming `name` otherwise.
"""
function parsed_date(v, name::String)
    v isa Date && return v
    v isa DateTime && return Date(v)
    v isa AbstractString ||
        config_error("[CONFIG] $name must be an ISO-8601 date (got $(repr(v))).")
    try
        return Date(v)
    catch
        config_error("[CONFIG] $name is not a parseable ISO-8601 date: $v")
    end
end

"""
    parsed_time(v, name::String) -> Time

Coerces a config value to `Time` (TOML local time or `HH:MM:SS` string) with
a `[CONFIG]` error naming `name` otherwise.
"""
function parsed_time(v, name::String)
    v isa Time && return v
    v isa AbstractString ||
        config_error("[CONFIG] $name must be a HH:MM:SS time (got $(repr(v))).")
    try
        return Time(v)
    catch
        config_error("[CONFIG] $name is not a parseable HH:MM:SS time: $v")
    end
end

"""
    hours_period(hours::Float64, name::String; positive::Bool = false) -> Millisecond

The `Millisecond` period of a duration given in hours, rounded to the
millisecond (contact-window and low-latency-period lengths). `name` is the
configuration key or the file cell the duration comes from. A duration of
2⁵³ ms or more is a `[CONFIG]` error that names it ([`checked_span`](@ref)).
With `positive`, so is a duration that rounds to 0 ms, half a millisecond or
less: a window of that length would open and close at one instant. The
delay of a triggered period is read without it and may round to zero.
"""
function hours_period(hours::Float64, name::String; positive::Bool = false)
    period = Millisecond(round(Int, MS_PER_HOUR * checked_span(hours, :h, name)))
    (positive && period <= Millisecond(0)) && config_error(
        "[CONFIG] $name = $hours h rounds to 0 ms: a duration is at least 1 ms on the millisecond grid.",
    )
    return period
end

"""
    schedule_csv_path(name::AbstractString) -> String

The file named by `contacts.schedule_csv`: `name` itself when it is
absolute or names an existing file relative to the working directory,
otherwise `name` under the project root (`PROJECT_ROOT[]`). The file need
not exist; [`contacts_settings`](@ref) reports a missing one.
"""
schedule_csv_path(name::AbstractString) =
    String(isabspath(name) || isfile(name) ? name : joinpath(PROJECT_ROOT[], name))

"""
    contacts_settings(cfg::AbstractDict) -> ContactsSettings

Validated `[contacts]` section: the ground-contact schedule layered on the
daily window of `[telemetry]`. Every key is optional; an absent section
gives the plain daily window.

  - `seasonal_extension_hours ≥ 0` (default 0): peak extension of the daily
    window, cosine-modulated over `season_period_days > 0` (default 365.25)
    and peaking at `season_peak_day_of_year ∈ [1, 366]` (default 172);
    `telemetry.session_duration_hours` plus the extension may not exceed
    24 h. Where the daily generator applies an extension of 1 s or more, the
    seasonal phase `2π (day of year − peak) / period` is finite on every day
    of a year: a period of about 10⁻³⁰⁵ days or more.
  - `[[contacts.passes]]` (`start` datetime, `duration_hours > 0`) or
    `schedule_csv` (columns `Start`, `DurationHours`, comma-separated, one
    pass per row and at least one; relative paths resolve against the
    current directory, then the project root) — an explicit,
    non-overlapping pass list that replaces the daily generator. The two
    forms are mutually exclusive.
  - `[[contacts.exceptions]]` (`date`, optional `start`, `duration_hours ∈
    [0, 24]`, `0` = missed pass): the window of that date verbatim, in
    place of the generated one; incompatible with an explicit schedule.
  - `low_latency_enabled` (default `true`), `low_latency_capacity_fraction
    ∈ (0, 1]` (default 1), and `[[contacts.low_latency_periods]]` (`start`,
    `duration_hours > 0`, optional `capacity_fraction`, `label`): extra
    contact windows at constant capacity; a nominal pass takes precedence
    where they overlap.
    Periods triggered by `[[events.markers]]`
    ([`event_marker_settings`](@ref)) are appended, labeled by the marker.

A pass or a period lasts at least 1 ms, rounded to the millisecond, and less
than 2⁵³ ms ([`hours_period`](@ref)). Malformed entries raise a `[CONFIG]`
error.
"""
function contacts_settings(cfg::AbstractDict)
    c = get(cfg, "contacts", Dict{String,Any}())
    tel = telemetry_settings(cfg)
    session_hours = tel.session_duration.value / 3600

    extension = checked_number(
        get(c, "seasonal_extension_hours", 0.0),
        "contacts.seasonal_extension_hours",
    )
    extension >= 0.0 || config_error(
        "[CONFIG] contacts.seasonal_extension_hours must be ≥ 0 (got $extension).",
    )
    session_hours + extension <= 24.0 || config_error(
        "[CONFIG] telemetry.session_duration_hours + contacts.seasonal_extension_hours = $(session_hours + extension) h exceeds 24 h.",
    )
    period =
        checked_number(get(c, "season_period_days", 365.25), "contacts.season_period_days")
    period > 0.0 ||
        config_error("[CONFIG] contacts.season_period_days must be > 0 (got $period).")
    peak = checked_number(
        get(c, "season_peak_day_of_year", 172.0),
        "contacts.season_peak_day_of_year",
    )
    1.0 <= peak <= 366.0 || config_error(
        "[CONFIG] contacts.season_peak_day_of_year must lie in [1, 366] (got $peak).",
    )

    schedule_csv = checked_string(get(c, "schedule_csv", ""), "contacts.schedule_csv")
    pass_entries = get(c, "passes", Any[])
    isempty(schedule_csv) ||
        isempty(pass_entries) ||
        config_error(
            "[CONFIG] contacts.schedule_csv and [[contacts.passes]] are mutually exclusive.",
        )
    passes = ContactWindow[]
    for (i, e) in enumerate(pass_entries)
        e isa AbstractDict ||
            config_error("[CONFIG] contacts.passes[$i] must be a table of pass keys.")
        start = parsed_datetime(get(e, "start", nothing), "contacts.passes[$i].start")
        hours = checked_number(
            get(e, "duration_hours", 0.0),
            "contacts.passes[$i].duration_hours";
            finite = true,
        )
        hours > 0.0 || config_error(
            "[CONFIG] contacts.passes[$i].duration_hours must be > 0 (got $hours).",
        )
        push!(
            passes,
            ContactWindow(
                start,
                start +
                hours_period(hours, "contacts.passes[$i].duration_hours"; positive = true),
            ),
        )
    end
    if !isempty(schedule_csv)
        path = schedule_csv_path(schedule_csv)
        isfile(path) || config_error("[CONFIG] contacts.schedule_csv not found: $path")
        df = read_schedule_csv(path)
        for col in ("Start", "DurationHours")
            hasproperty(df, Symbol(col)) ||
                config_error("[CONFIG] contacts.schedule_csv lacks the column $col.")
        end
        # An empty pass list is how the model says "no schedule": a file
        # without rows would run the daily window unannounced.
        isempty(df) && config_error(
            "[CONFIG] contacts.schedule_csv holds no pass ($path): a schedule needs at least one row. Without the key the daily contact window applies.",
        )
        for (i, r) in enumerate(eachrow(df))
            start = parsed_datetime(r.Start, "contacts.schedule_csv row $i Start")
            # One cell that is no number makes the parser read the whole
            # column as text: each cell is judged by itself, so that the
            # error names the row that holds it.
            hours = checked_number(
                schedule_duration(r.DurationHours),
                "contacts.schedule_csv row $i DurationHours";
                finite = true,
            )
            hours > 0.0 || config_error(
                "[CONFIG] contacts.schedule_csv row $i DurationHours must be > 0 (got $hours).",
            )
            push!(
                passes,
                ContactWindow(
                    start,
                    start + hours_period(
                        hours,
                        "contacts.schedule_csv row $i DurationHours";
                        positive = true,
                    ),
                ),
            )
        end
    end
    sort!(passes; by = w -> w.start)
    for i in 2:length(passes)
        passes[i].start >= passes[i-1].stop || config_error(
            "[CONFIG] contact passes overlap: $(passes[i-1].start) – $(passes[i-1].stop) and $(passes[i].start) – $(passes[i].stop).",
        )
    end

    # The daily generator extends the pass by the cosine of the seasonal
    # phase 2π (day of year − peak) / period, taken up to `farthest` days
    # from the peak day: it is finite on every day of a year, or refused.
    farthest = max(peak - 1.0, 366.0 - peak)
    isempty(passes) &&
        round(Int, 3600 * extension) != 0 &&
        !isfinite(2π * farthest / period) &&
        config_error(
            "[CONFIG] contacts.season_period_days = $period is too short: the seasonal phase 2π · days / period is not finite $farthest days from season_peak_day_of_year = $peak.",
        )

    exceptions = Dict{Date,Tuple{Time,Second}}()
    exception_entries = get(c, "exceptions", Any[])
    isempty(passes) ||
        isempty(exception_entries) ||
        config_error(
            "[CONFIG] [[contacts.exceptions]] modify the daily window and cannot combine with an explicit pass schedule.",
        )
    for (i, e) in enumerate(exception_entries)
        e isa AbstractDict || config_error(
            "[CONFIG] contacts.exceptions[$i] must be a table of exception keys.",
        )
        date = parsed_date(get(e, "date", nothing), "contacts.exceptions[$i].date")
        haskey(exceptions, date) &&
            config_error("[CONFIG] contacts.exceptions[$i] repeats the date $date.")
        start =
            parsed_time(get(e, "start", tel.session_start), "contacts.exceptions[$i].start")
        hours = checked_number(
            get(e, "duration_hours", session_hours),
            "contacts.exceptions[$i].duration_hours",
        )
        0.0 <= hours <= 24.0 || config_error(
            "[CONFIG] contacts.exceptions[$i].duration_hours must lie in [0, 24] (got $hours).",
        )
        exceptions[date] = (start, Second(round(Int, 3600 * hours)))
    end

    enabled =
        checked_flag(get(c, "low_latency_enabled", true), "contacts.low_latency_enabled")
    default_fraction = checked_number(
        get(c, "low_latency_capacity_fraction", 1.0),
        "contacts.low_latency_capacity_fraction",
    )
    0.0 < default_fraction <= 1.0 || config_error(
        "[CONFIG] contacts.low_latency_capacity_fraction must lie in (0, 1] (got $default_fraction).",
    )
    periods = ContactWindow[]
    for (i, e) in enumerate(get(c, "low_latency_periods", Any[]))
        e isa AbstractDict || config_error(
            "[CONFIG] contacts.low_latency_periods[$i] must be a table of period keys.",
        )
        start = parsed_datetime(
            get(e, "start", nothing),
            "contacts.low_latency_periods[$i].start",
        )
        hours = checked_number(
            get(e, "duration_hours", 0.0),
            "contacts.low_latency_periods[$i].duration_hours";
            finite = true,
        )
        hours > 0.0 || config_error(
            "[CONFIG] contacts.low_latency_periods[$i].duration_hours must be > 0 (got $hours).",
        )
        fraction = checked_number(
            get(e, "capacity_fraction", default_fraction),
            "contacts.low_latency_periods[$i].capacity_fraction",
        )
        0.0 < fraction <= 1.0 || config_error(
            "[CONFIG] contacts.low_latency_periods[$i].capacity_fraction must lie in (0, 1] (got $fraction).",
        )
        label =
            checked_string(get(e, "label", ""), "contacts.low_latency_periods[$i].label")
        push!(
            periods,
            ContactWindow(
                start,
                start + hours_period(
                    hours,
                    "contacts.low_latency_periods[$i].duration_hours";
                    positive = true,
                ),
                fraction,
                true,
                label,
            ),
        )
    end
    for m in event_marker_settings(cfg)
        m.low_latency_duration_hours > 0.0 || continue
        start =
            m.time + hours_period(
                m.low_latency_after_hours,
                "low_latency_after_hours of the marker \"$(m.label)\"",
            )
        fraction =
            isnan(m.low_latency_capacity_fraction) ? default_fraction :
            m.low_latency_capacity_fraction
        push!(
            periods,
            ContactWindow(
                start,
                start + hours_period(
                    m.low_latency_duration_hours,
                    "low_latency_duration_hours of the marker \"$(m.label)\"";
                    positive = true,
                ),
                fraction,
                true,
                m.label,
            ),
        )
    end
    sort!(periods; by = w -> w.start)

    return (
        seasonal_extension_hours = extension,
        season_period_days = period,
        season_peak_day_of_year = peak,
        schedule_csv = schedule_csv,
        passes = passes,
        exceptions = exceptions,
        low_latency_enabled = enabled,
        low_latency_capacity_fraction = default_fraction,
        low_latency_periods = periods,
    )
end
