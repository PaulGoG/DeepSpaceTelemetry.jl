"""
    VirtualInstrument

Science-payload data source. The synthetic payload is a binary flag series:
`0` on a segment holding noise only, `1` on a segment holding a flagged
signal, the flagged segments being those whose content span holds an event
marker. The alternative source is an external CSV time series whose row `r`
is the sample at `origin + (r − 1) / sample_rate`. An external file may
carry several columns; those configured are ingested as one payload, each
segment a samples × columns matrix, under one link accounting: one batch,
one transfer, and one loss draw for all columns.

The instrument samples on a fixed grid anchored at the payload origin, the
content instant of payload row 1. A generation gap suppresses whole segments
of that grid and a restarted instrument resumes on it, so segment
identifiers and payload rows follow from the content epoch alone.

The telemetry layers do not read the payload. The flag series states which
delivered samples belong to an event; a physical noise or waveform model is
supplied through the external source.
"""
module VirtualInstrument

using ..TelemetryCore: TelemetryCore
using CSV: CSV
using DataFrames: DataFrames, DataFrame
using Dates: Dates, DateTime, Millisecond

"""
    PayloadSource

Origin of the samples of an [`InstrumentState`](@ref). A source implements
`segment_samples(source, epoch, stop, first_row, n_samples) -> Matrix{Float32}`,
the samples × columns matrix of the segment with content span `[epoch, stop)` whose first
sample is payload row `first_row`. Both addresses describe the same segment;
a source reads the one it is indexed by.
"""
abstract type PayloadSource end

"""
    FlaggedSignal(instants::Vector{DateTime})

Synthetic binary payload: a segment is `1` throughout when its content span
`[epoch, stop)` holds one of `instants`, and `0` otherwise. The instants are
the event markers of the scenario, so the series is declared by the
configuration and involves no random draw.
"""
struct FlaggedSignal <: PayloadSource
    instants::Vector{DateTime}
    FlaggedSignal(instants::Vector{DateTime}) = new(sort(instants))
end

"""
    ExternalSeries(samples::Matrix{Float32})

Externally supplied time series addressed by payload row: row `r` of
`samples` is payload row `r`, the sample at `origin + (r − 1) / sample_rate`
of the [`InstrumentState`](@ref) that reads it, with one matrix column per
payload column. Rows past the end read as zeros.
"""
struct ExternalSeries <: PayloadSource
    samples::Matrix{Float32}
end

# Named apart from the module: a struct sharing the module's name, once
# exported, shadows the module binding in downstream `using` scopes and
# breaks qualified access (`VirtualInstrument.next_segment!`).
"""
    InstrumentState(origin, sample_rate, segment_duration_sec, data_source, ext_path;
                    markers = EventMarker[], columns = String[])

State of the science payload: the payload origin `origin` (the content
instant of payload row 1 and of segment 1), the content instant `last_t` of
the next segment, the segment geometry, the [`PayloadSource`](@ref) the
samples come from, and the names `columns` of the payload columns its
segments carry.

Segments open on the grid `origin + k · segment_duration_sec`, `k ≥ 0`: the
segment opening at `epoch` has the identifier
`(epoch − origin) / segment_duration_sec + 1` ([`segment_id`](@ref)) and
starts at payload row [`payload_row`](@ref). The content clock starts at the
origin and stays on the grid across a generation gap ([`advance_to!`](@ref))
and in the instrument of a restarted emitter ([`resumed`](@ref)), so
identifiers do not repeat within a run and the payload continues at the rows
of the resumed content instant.

`data_source = "synthetic"` builds a [`FlaggedSignal`](@ref) from the
instants of `markers`, one column named
[`TelemetryCore.PAYLOAD_COLUMN_DEFAULT`](@ref); a non-empty `columns` is
then an `ArgumentError`. `"external"` reads the CSV at `ext_path` into an
[`ExternalSeries`](@ref) through [`read_external_series`](@ref), which
states the column selection and the `[CONFIG]` errors.
`segment_duration_sec` must be a whole number of milliseconds
([`TelemetryCore.segment_period`](@ref)) and hold at least one sample.
"""
mutable struct InstrumentState{S<:PayloadSource}
    const origin::DateTime
    last_t::DateTime
    const sample_rate::Float64
    const segment_duration_sec::Float64
    const source::S
    const columns::Vector{String}
end

function InstrumentState(
    origin::DateTime,
    sample_rate::Float64,
    segment_duration_sec::Float64,
    data_source::String,
    ext_path::String;
    markers::Vector{TelemetryCore.EventMarker} = TelemetryCore.EventMarker[],
    columns::Vector{String} = String[],
)
    sample_rate > 0 || throw(ArgumentError("sample_rate must be > 0 (got $sample_rate)."))
    TelemetryCore.segment_period(segment_duration_sec)
    TelemetryCore.samples_per_segment(sample_rate, segment_duration_sec)
    if data_source == "external"
        samples, payload_columns = read_external_series(ext_path, columns)
        return InstrumentState(
            origin,
            origin,
            sample_rate,
            segment_duration_sec,
            ExternalSeries(samples),
            payload_columns,
        )
    elseif data_source == "synthetic"
        isempty(columns) || throw(
            ArgumentError(
                "payload columns apply to data_source = \"external\" only (got $columns).",
            ),
        )
        return InstrumentState(
            origin,
            origin,
            sample_rate,
            segment_duration_sec,
            FlaggedSignal([m.time for m in markers]),
            [TelemetryCore.PAYLOAD_COLUMN_DEFAULT],
        )
    else
        throw(
            ArgumentError(
                "data_source must be \"synthetic\" or \"external\" (got \"$data_source\").",
            ),
        )
    end
end

"""
    segment_boundary(origin::DateTime, period::Millisecond, t::DateTime) -> DateTime

The first instant of the grid `origin + k · period` (`k` integer) at or
after `t`.
"""
function segment_boundary(origin::DateTime, period::Millisecond, t::DateTime)
    return origin + period * cld((t - origin).value, period.value)
end

"""
    payload_samples(column::AbstractVector{<:Real}, label::String, path::String) -> Vector{Float32}

The cells of a numeric column of the external series as `Float32` samples,
each rounded to the nearest one. `label` is the name of the column preceded
by a space, or empty for a column without a name; it enters the message with
`path`. A finite cell that rounds to an infinite `Float32`, from
3.4028235677973366·10³⁸ in magnitude on (the largest `Float32` is
3.4028235·10³⁸), is a `[CONFIG]` error that names its data row, the row under
the header as the parser counts it: converted, it would enter the payload as
an infinite sample. `NaN` and infinite cells are passed on as the parser
reads them, a literal beyond the range of `Float64` among them. A cell of
7·10⁻⁴⁶ or less in magnitude rounds to zero, and one below 1.1754942807573643·10⁻³⁸ to a
subnormal `Float32` of fewer digits; neither is reported. A column of `true`
and `false` gives ones and zeros.
"""
function payload_samples(column::AbstractVector{<:Real}, label::String, path::String)
    samples = Vector{Float32}(column)
    row = findfirst(
        i -> isfinite(column[i]) && !isfinite(samples[i]),
        eachindex(column, samples),
    )
    row === nothing || TelemetryCore.config_error(
        "[CONFIG] External data column$label in $path holds a value beyond the range of Float32 at data row $row ($(column[row])): the largest Float32 is 3.4028235·10³⁸.",
    )
    return samples
end

"""
    read_external_series(ext_path::String, columns::Vector{String} = String[]) -> Tuple{Matrix{Float32},Vector{String}}

The external payload series of the CSV at `ext_path`, relative paths resolved
against the project root as in `validate_config`, as a samples × columns
matrix and the names of its columns. An empty `columns` takes the column
`Amplitude` when present and the first column otherwise, named
[`TelemetryCore.PAYLOAD_COLUMN_DEFAULT`](@ref); otherwise the listed columns
are taken in that order under their own names. A column is taken at the
place of its name in the header as the parser reads it
([`TelemetryCore.csv_header`](@ref)), whatever the delimiter and wherever the
header row stands, and names are compared as the validation compares them
([`TelemetryCore.csv_column_name`](@ref)): padding and surrounding quotes do
not count. The names the parser gives the columns of its table, which
numbers a name it finds repeated and names a column that has none, play no
part. A column of `true` and `false` counts as numeric and gives ones and
zeros. Every failure — an absent file, a name listed twice, an unparsable or
empty table, a file in UTF-16 or UTF-32, a row with more or fewer fields than
the header, a column to be read that the header names more than once, an
absent column, a column that is not numeric or holds missing values, a
finite value beyond the range of `Float32` ([`payload_samples`](@ref)) — is a
`[CONFIG]` error naming the file.
"""
function read_external_series(ext_path::String, columns::Vector{String} = String[])
    resolved =
        isabspath(ext_path) ? ext_path : joinpath(TelemetryCore.PROJECT_ROOT[], ext_path)
    isfile(resolved) || TelemetryCore.config_error(
        "[CONFIG] External data source specified but file not found at: $resolved",
    )
    # A name listed twice would be read twice under one name.
    allunique(columns) || TelemetryCore.config_error(
        "[CONFIG] The columns to read from the external data CSV at $resolved must be unique (got $columns).",
    )
    # A row with more or fewer fields than the header is an error, not a
    # warning: a decimal comma would enter the payload as its integer part.
    # The header is read first, as the parser reads it and before it numbers
    # the names it finds repeated.
    header, df = try
        (
            TelemetryCore.csv_header(resolved),
            CSV.read(resolved, DataFrame; stripwhitespace = true, on_error = :error),
        )
    catch e
        TelemetryCore.file_fault(e) || rethrow()
        TelemetryCore.config_error(
            "[CONFIG] Failed to parse external data CSV at $resolved: $(first(split(sprint(showerror, e), '\n')))",
        )
    end
    # A column is taken at the place of its name in the header row, never by
    # the names of the parsed table: the parser numbers a name it finds
    # repeated and gives a column without a name one of its own (`Column2`
    # for the second), which a header may hold as well.
    length(header) == DataFrames.ncol(df) || TelemetryCore.config_error(
        "[CONFIG] Failed to parse external data CSV at $resolved: the header row holds $(length(header)) names and the table $(DataFrames.ncol(df)) columns.",
    )
    # A name to be read that the header holds more than once, padding and
    # quotes apart, is refused, as the validation refuses it: which of the
    # columns is meant is not for the reader to choose.
    repeated = TelemetryCore.ambiguous_names(header, columns)
    isempty(repeated) || TelemetryCore.config_error(
        "[CONFIG] External data CSV at $resolved names a column more than once, padding and quotes apart: $(join(repeated, ", ")).",
    )
    isempty(df) && TelemetryCore.config_error(
        "[CONFIG] External data CSV at $resolved contains no rows.",
    )
    if isempty(columns)
        place = something(findfirst(==(TelemetryCore.PAYLOAD_COLUMN_DEFAULT), header), 1)
        column = df[!, place]
        eltype(column) <: Real || TelemetryCore.config_error(
            "[CONFIG] External data column in $resolved must be numeric with no missing values (got eltype $(eltype(column))).",
        )
        # The message names the column as its header does.
        label = isempty(header[place]) ? "" : " " * header[place]
        return (
            reshape(payload_samples(column, label, resolved), :, 1),
            [TelemetryCore.PAYLOAD_COLUMN_DEFAULT],
        )
    end
    samples = Matrix{Float32}(undef, DataFrames.nrow(df), length(columns))
    for (j, name) in enumerate(columns)
        # A column without a name is not asked for by name.
        place = isempty(name) ? nothing : findfirst(==(name), header)
        place === nothing && TelemetryCore.config_error(
            "[CONFIG] External data CSV at $resolved lacks the column $name.",
        )
        column = df[!, place]
        eltype(column) <: Real || TelemetryCore.config_error(
            "[CONFIG] External data column $name in $resolved must be numeric with no missing values (got eltype $(eltype(column))).",
        )
        samples[:, j] = payload_samples(column, " $name", resolved)
    end
    return samples, copy(columns)
end

"""
    segment_samples(source::PayloadSource, epoch, stop, first_row, n_samples) -> Matrix{Float32}

The `n_samples` samples of the segment with content span `[epoch, stop)`,
whose first sample is payload row `first_row`, as an `n_samples` × columns
matrix: one column for a [`FlaggedSignal`](@ref), one per payload column for
an [`ExternalSeries`](@ref). A `FlaggedSignal` is addressed by the span, an
`ExternalSeries` by the rows `first_row … first_row + n_samples − 1`, rows
past its end read as zeros in every column; both are stateless, so the
samples of a segment depend on its position on the payload grid alone.
"""
function segment_samples(
    source::FlaggedSignal,
    epoch::DateTime,
    stop::DateTime,
    ::Int,
    n_samples::Int,
)
    first_at_or_after = searchsortedfirst(source.instants, epoch)
    flagged =
        first_at_or_after <= length(source.instants) &&
        source.instants[first_at_or_after] < stop
    return fill(Float32(flagged), n_samples, 1)
end

function segment_samples(
    source::ExternalSeries,
    ::DateTime,
    ::DateTime,
    first_row::Int,
    n_samples::Int,
)
    first_row >= 1 || throw(ArgumentError("first_row must be ≥ 1 (got $first_row)."))
    n_rows = size(source.samples, 1)
    data = zeros(Float32, n_samples, size(source.samples, 2))
    available = n_rows - first_row + 1
    if available < n_samples
        @warn "[INSTRUMENT] External data exhausted at row $(max(first_row, n_rows + 1)) of " *
              "$(n_rows): padding with zeros from here on. " *
              "Provide a longer series or shorten the mission." maxlog = 1
    end
    n_copied = clamp(available, 0, n_samples)
    if n_copied > 0
        data[1:n_copied, :] .= @view source.samples[first_row:(first_row+n_copied-1), :]
    end
    return data
end

"""
    segment_id(vi::InstrumentState, epoch::DateTime) -> Int

Identifier of the segment opening at `epoch`,
`(epoch − origin) / segment_duration_sec + 1`: segment 1 opens at the
payload origin. `ArgumentError` when `epoch` precedes the origin or is not
a grid instant.
"""
function segment_id(vi::InstrumentState, epoch::DateTime)
    period_ms = TelemetryCore.segment_period(vi.segment_duration_sec).value
    offset_ms = (epoch - vi.origin).value
    (offset_ms >= 0 && offset_ms % period_ms == 0) || throw(
        ArgumentError(
            "$epoch is not a segment boundary of the payload grid (origin $(vi.origin), period $period_ms ms).",
        ),
    )
    return offset_ms ÷ period_ms + 1
end

"""
    payload_row(vi::InstrumentState, segment_id::Integer) -> Int

Payload row of the first sample of segment `segment_id`,
`(segment_id − 1) · n + 1` with `n` = [`TelemetryCore.samples_per_segment`](@ref). When
`sample_rate × segment_duration_sec` is an integer this is
`(epoch − origin) · sample_rate + 1`, the row whose instant is the segment's
content epoch; otherwise (a configuration that validation refuses since
3.5.0) consecutive segments still read consecutive, disjoint rows.
"""
function payload_row(vi::InstrumentState, segment_id::Integer)
    n_samples = TelemetryCore.samples_per_segment(vi.sample_rate, vi.segment_duration_sec)
    return (segment_id - 1) * n_samples + 1
end

"""
    advance_to!(vi::InstrumentState, t::DateTime) -> DateTime

Resumes the content clock at the first grid instant at or after `t` after a
generation gap. The sampling phase of the payload origin is kept: a gap
suppresses whole segments and never shifts the grid. A `t` at or before the
current content instant leaves the clock unchanged. Returns the new content
instant.
"""
function advance_to!(vi::InstrumentState, t::DateTime)
    if t > vi.last_t
        period = TelemetryCore.segment_period(vi.segment_duration_sec)
        vi.last_t = segment_boundary(vi.origin, period, t)
    end
    return vi.last_t
end

"""
    resumed(vi::InstrumentState, t::DateTime) -> InstrumentState

The instrument of a restarted emitter: the payload origin, segment geometry,
and source of `vi` — an external series is not read again — with the
content clock at the first grid instant at or after `t`, and never before
the content instant of `vi`, so the replacement cannot repeat a segment of
its predecessor.
"""
function resumed(vi::InstrumentState, t::DateTime)
    period = TelemetryCore.segment_period(vi.segment_duration_sec)
    return InstrumentState(
        vi.origin,
        segment_boundary(vi.origin, period, max(t, vi.last_t)),
        vi.sample_rate,
        vi.segment_duration_sec,
        vi.source,
        vi.columns,
    )
end

"""
    next_segment!(vi::InstrumentState) -> DataSegment

The next segment of science data, stamped with its content epoch and its
[`segment_id`](@ref); advances the content clock by one segment period.
"""
function next_segment!(vi::InstrumentState)
    period = TelemetryCore.segment_period(vi.segment_duration_sec)
    n_samples = TelemetryCore.samples_per_segment(vi.sample_rate, vi.segment_duration_sec)
    id = segment_id(vi, vi.last_t)
    data = segment_samples(
        vi.source,
        vi.last_t,
        vi.last_t + period,
        payload_row(vi, id),
        n_samples,
    )
    segment = TelemetryCore.DataSegment(id, vi.last_t, data, vi.columns)
    vi.last_t += period
    return segment
end

end # module VirtualInstrument
