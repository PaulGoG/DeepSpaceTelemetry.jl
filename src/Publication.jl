"""
    Publication

Publication figure export: every figure of a run re-rendered at a declared
printed width in a vector format, into one directory with a provenance
sidecar, so a manuscript's figure directory is populated from the run
that produced the numbers ([`export_publication_figures`](@ref)). The
figures are drawn by the post-processing's own functions; the export changes
only the print scale ([`PlotTheme.style_for_width`](@ref)), the format, the
destination, and the file-name suffix carrying the run ID.
"""
module Publication

using ..TelemetryCore: TelemetryCore
using ..PlotTheme
using ..MissionFigures
using Dates: now
using SHA: sha256
using TOML: TOML

# Entry points of the driver, versioned with the file contract (Design Principles).
public export_publication_figures

"""
    export_publication_figures(run_dir::String; format = "pdf", column_width_mm = 178.0, export_dir = "") -> Vector{String}

Renders the mission summary, the session figures (as the run's configuration
switches and caps them), and the figure products flagged in
`post_processing.figures` (the metrology figures, the batch-state raster) at
`column_width_mm`, the standard layout scaled as a whole to this printed
width, in `format` (`"pdf"` or `"svg"`) into `export_dir` (default
`<run_dir>/publication`). Each file is named `<stem>__<run_id>.<format>`, and
`PROVENANCE.toml` is written beside them ([`write_provenance`](@ref)). The
metrology tables of the run are not rewritten. Returns the figure paths.
"""
function export_publication_figures(
    run_dir::String;
    format::String = "pdf",
    column_width_mm::Real = 178.0,
    export_dir::String = "",
)
    isdir(run_dir) ||
        throw(ArgumentError("[PUBLICATION] Run directory not found: $run_dir"))
    format in ("pdf", "svg") || throw(
        ArgumentError("[PUBLICATION] format must be \"pdf\" or \"svg\" (got \"$format\")."),
    )
    column_width_mm > 0 || throw(
        ArgumentError("[PUBLICATION] column_width_mm must be > 0 (got $column_width_mm)."),
    )
    run_id = basename(rstrip(run_dir, '/'))
    dir = isempty(export_dir) ? joinpath(run_dir, "publication") : abspath(export_dir)
    mkpath(dir)
    style = PlotTheme.style_for_width(column_width_mm)
    suffix = "__" * run_id
    formats = (format,)
    cfg = TelemetryCore.load_run_config(run_dir)
    post_processing = TelemetryCore.post_processing_settings(cfg)
    ground = TelemetryCore.ground_settings(cfg)

    paths = MissionFigures.generate_mission_plots(
        run_dir;
        style,
        plots_dir = dir,
        formats,
        suffix,
    )
    for product in TelemetryCore.FIGURE_PRODUCTS
        getproperty(post_processing.figures, product.flag) || continue
        p = TelemetryCore.render_figure_product(
            Val(product.flag),
            run_dir,
            post_processing,
            ground;
            style,
            plots_dir = dir,
            formats,
            suffix,
        )
        p === nothing || push!(paths, p)
    end
    write_provenance(dir, run_dir, cfg, paths, Float64(column_width_mm), format)
    @info "[POST] Publication figures exported: $(length(paths)) files in $dir."
    return paths
end

"""
    write_provenance(dir, run_dir, cfg, paths, column_width_mm, format) -> String

Writes `<dir>/PROVENANCE.toml` (an existing file is rotated): the run ID
and directory, the export instant, width and format, the package version
and the source identity recorded in the run snapshot (`git_commit`,
`git_tree_sha1`, `git_dirty`), the SHA-256 of the snapshot, and the
exported file names.
"""
function write_provenance(
    dir::String,
    run_dir::String,
    cfg::AbstractDict,
    paths::Vector{String},
    column_width_mm::Float64,
    format::String,
)
    platform =
        get(get(cfg, "provenance", Dict{String,Any}()), "platform", Dict{String,Any}())
    snapshot = joinpath(run_dir, "config_snapshot.toml")
    record = Dict{String,Any}(
        "export" => Dict{String,Any}(
            "run_id" => basename(rstrip(run_dir, '/')),
            "run_directory" => abspath(run_dir),
            "exported_at" => string(now()),
            "column_width_mm" => column_width_mm,
            "format" => format,
            "package_version" => string(
                get(platform, "package_version", string(pkgversion(Publication))),
            ),
            "git_commit" => string(get(platform, "git_commit", "")),
            "git_tree_sha1" => string(get(platform, "git_tree_sha1", "")),
            "git_dirty" => Bool(get(platform, "git_dirty", false)),
            "config_snapshot_sha256" =>
                isfile(snapshot) ? bytes2hex(sha256(read(snapshot))) : "",
            "figures" => [basename(p) for p in paths],
        ),
    )
    path = joinpath(dir, "PROVENANCE.toml")
    TelemetryCore.backup_existing(path)
    open(path, "w") do io
        TOML.print(io, record)
    end
    return path
end

# The publication export, run by `Supervisor.post_process!` with the
# `[post_processing.publication]` settings as keywords.
function TelemetryCore.render_figure_product(
    ::Val{:publication},
    run_dir::String,
    post_processing::NamedTuple,
    ground::NamedTuple;
    format,
    column_width_mm,
    export_dir,
)
    return export_publication_figures(run_dir; format, column_width_mm, export_dir)
end

end # module Publication
