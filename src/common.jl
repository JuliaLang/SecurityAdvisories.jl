import Repology
using JSON3: JSON3
using TOML: TOML
using Pkg: Pkg, Registry
using Tar: Tar
using CodecZlib: GzipDecompressorStream
using DataStructures: OrderedDict, DefaultDict
using Dates: Dates
using TimeZones: TimeZones
using GeneralMetadata: GeneralMetadata
using HistoricalStdlibVersions: HistoricalStdlibVersions

const PREFIX="JLSEC"

exists(advisory, key) = haskey(advisory, key) && is_populated(advisory[key])
exists(advisory, key, keys...) = exists(advisory, key) && exists(advisory[key], keys...)
is_populated(::Nothing) = false
is_populated(::Missing) = false
is_populated(s::AbstractString) = !isempty(strip(s))
is_populated(A::AbstractArray) = !isempty(A)
is_populated(d::AbstractDict) = !isempty(d)
is_populated(::Any) = true

struct VersionRange{V<:Union{VersionNumber, VersionString}}
    lb::V
    ub::V
    lbinclusive::Bool
    ubinclusive::Bool
end
VersionRange(x::AbstractString; project=nothing) = VersionRange{VersionString}(x; project)
VersionRange{T}(x::AbstractString; project=nothing) where {T<:Union{VersionNumber, VersionString}} = something(tryparse(VersionRange{T}, x; project))
function Base.in(x::T, r::VersionRange{T}) where {T<:Union{VersionNumber, VersionString}}
    return (r.lbinclusive ? x >= r.lb : x > r.lb) &&
           (r.ubinclusive ? x <= r.ub : x < r.ub)
end
function Base.:(<)(x::T, r::VersionRange{T}) where {T<:Union{VersionNumber, VersionString}}
    return (r.lbinclusive ? x < r.lb : x <= r.lb)
end
function Base.:(>)(x::T, r::VersionRange{T}) where {T<:Union{VersionNumber, VersionString}}
    return (r.ubinclusive ? x > r.ub : x >= r.ub)
end
Base.:(==)(a::VersionRange, b::VersionRange) = (==)((a.lb, a.lbinclusive, a.ub, a.ubinclusive), (b.lb, b.lbinclusive, b.ub, b.ubinclusive))
Base.hash(a::VersionRange, h::UInt) = hash((a.lb, a.lbinclusive, a.ub, a.ubinclusive), hash(0x80ebd9334ee9e2b1, h))
Base.isless(a::VersionRange, b::VersionRange) =
    bound_isless(lower_bound_tuple(a), lower_bound_tuple(b)) ||
    (bound_equivalent(lower_bound_tuple(a), lower_bound_tuple(b)) && bound_isless(upper_bound_tuple(a), upper_bound_tuple(b)))
Base.tryparse(::Type{VersionRange}, x::AbstractString; project=nothing) = tryparse(VersionRange{VersionString}, x; project)
# The Repology project whose versioning scheme a `VersionString` range's bounds follow, if any
version_project(r::VersionRange{VersionString}) = something(r.lb.project, r.ub.project, Some(nothing))
parse_bound(::Type{VersionString}, str, project) = VersionString(str, project)
function parse_bound(::Type{V}, str, project) where {V}
    isnothing(project) || throw(ArgumentError("only VersionString bounds follow a project's versioning scheme"))
    return tryparse(V, str)
end
"""
    tryparse(VersionRange{V}, str; project=nothing)

Parse a GitHub- or EUVD-style range. `VersionString` bounds follow the Repology `project`'s versioning scheme, if given.
"""
function Base.tryparse(::Type{VersionRange{V}}, arg::AbstractString; project=nothing) where {V}
    # This supports parsing both GitHub and EUVD-like range syntaxes.
    # GHSA range format is described at:
    #   https://docs.github.com/en/graphql/reference/objects#securityvulnerability
    #   "= 0.2.0" denotes a single vulnerable version.
    #   "<= 1.0.8" denotes a version range up to and including the specified version
    #   "< 0.1.11" denotes a version range up to, but excluding, the specified version
    #   ">= 4.3.0, < 4.3.5" denotes a version range with a known minimum and maximum version.
    #   ">= 0.0.1" denotes a version range with a known minimum, but no known maximum.
    #   (Undocumented) ">" is also a valid operator.
    # EUVD does something similar, albeit with unicode equivalents (≤ and maybe ≥?) and an optional
    #   inclusive lower bound on the LHS of a less-than operator, sometimes comma-separated:
    #   both "26.0.0<36.0.3" and "26.0.0, < 36.0.3" denote ">= 26.0.0, < 36.0.3"
    # The special string "*" denotes all versions
    str = strip(arg)
    if str == "*"
        return VersionRange{V}(typemin(V), typemax(V), true, true)
    elseif startswith(str, "=")
        # An exact version number
        v = parse_bound(V, strip(chopprefix(str, "=")), project)
        isnothing(v) && return nothing
        return VersionRange{V}(v, v, true, true)
    elseif startswith(str, r"[<≤]")
        # An upper bound only, with an implicit minimum lower bound
        ub = parse_bound(V, strip(chopprefix(str, r"(?:<=|≤|<)")), project)
        isnothing(ub) && return nothing
        return VersionRange{V}(typemin(V), ub, true, startswith(str, r"(?:<=|≤)"))
    elseif startswith(str, r"[>≥]")
        # A lower bound that may have a comma-separated upper bound that follows
        parts = split(str, r",\s*(?=[<≤])", limit=2, keepempty=false)
        lower, upper = parts[1], get(parts, 2, string("<=",typemax(V)))
        lb = parse_bound(V, strip(chopprefix(lower, r"(?:>=|≥|>)")), project)
        isnothing(lb) && return nothing
        ub = parse_bound(V, strip(chopprefix(upper, r"(?:<=|≤|<)")), project)
        isnothing(ub) && return nothing
        return VersionRange{V}(lb, ub, startswith(lower, r"(?:>=|≥)"), startswith(upper, r"(?:<=|≤)"))
    elseif count(in(('<','≤')), str) == 1
        # This is an EUVD-style range, with an inclusive lower bound (optionally followed
        # by a comma) and an upper bound
        parts = split(str, r",?\s*(?=[<≤])", limit=2, keepempty=false)
        length(parts) == 2 || return nothing
        lower, upper = parts
        contains(lower, ',') && return nothing # only the one comma before the operator is allowed
        lb = parse_bound(V, strip(lower), project)
        isnothing(lb) && return nothing
        ub = parse_bound(V, strip(chopprefix(upper, r"(?:<=|≤|<)")), project)
        isnothing(ub) && return nothing
        return VersionRange{V}(lb, ub, true, startswith(upper, r"(?:<=|≤)"))
    end
    return nothing
end
function Base.show(io::IO, r::VersionRange)
    show(io, typeof(r))
    print(io, "(")
    show(io, string(r))
    print(io, ")")
    return nothing
end
has_lower_bound(r::VersionRange{T}) where {T} = !(r.lb == typemin(T) && r.lbinclusive)
has_upper_bound(r::VersionRange{T}) where {T} = !(r.ub == typemax(T) && r.ubinclusive)
function Base.print(io::IO, r::VersionRange)
    if r.lb == r.ub && r.lbinclusive && r.ubinclusive
        print(io, "= ", r.lb)
    elseif !has_lower_bound(r) && !has_upper_bound(r)
        print(io, "*")
    else
        if has_lower_bound(r)
            print(io, r.lbinclusive ? ">=" : ">", " ", r.lb)
        end
        if has_upper_bound(r)
            has_lower_bound(r) && print(io, ", ")
            print(io, r.ubinclusive ? "<=" : "<", " ", string(r.ub))
        end
    end
end
# Simple helpers for sorting correctly
lower_bound_tuple(r::VersionRange) = (r.lb, !r.lbinclusive) # inclusive lower bounds are smaller than exclusive ones — they include a smaller version than their exclusive counterparts
upper_bound_tuple(r::VersionRange) = (r.ub, r.ubinclusive)  # whereas inclusive upper bounds are bigger — they include a bigger version
# Tuple comparisons break ties with `isequal`, which misses versions a project's scheme orders equally (1.0 and 1.0.0)
version_equivalent(a, b) = !isless(a, b) && !isless(b, a)
bound_isless((a, ai), (b, bi)) = isless(a, b) || (version_equivalent(a, b) && isless(ai, bi))
bound_equivalent(a, b) = !bound_isless(a, b) && !bound_isless(b, a)
function overlaps(a::VersionRange, b::VersionRange)
    smaller, bigger = a < b ? (a, b) : (b, a)
    # Ranges order by lower bound then upper bound, so the "smaller" range overlaps the "bigger" one if:
    # their lower bounds are the same, or the upper bound of the smaller one reaches into the bigger one
    return (bound_equivalent(lower_bound_tuple(smaller), lower_bound_tuple(bigger)) ||
            !bound_isless(upper_bound_tuple(smaller), lower_bound_tuple(bigger)))
end
function merge_ranges(ranges)
    ranges = issorted(ranges) ? ranges : sort(ranges)
    new_ranges = eltype(ranges)[]
    base = nothing
    for rng in ranges
        base === nothing && (base = rng; continue) # first iteration
        # Incrementally widen `base` to "gobble up" any subsequent ranges it overlaps or _touches_ (if at least one endpoint is inclusive)
        if overlaps(base, rng) || (version_equivalent(base.ub, rng.lb) && (base.ubinclusive || rng.lbinclusive))
            ubtuple = bound_isless(upper_bound_tuple(base), upper_bound_tuple(rng)) ? upper_bound_tuple(rng) : upper_bound_tuple(base)
            base = VersionRange(base.lb, ubtuple[1], base.lbinclusive, ubtuple[2])
        else
            push!(new_ranges, base)
            base = rng
        end
    end
    base !== nothing && push!(new_ranges, base)
    return new_ranges
end

function osv_events(rngs)
    allequal(r->r.ubinclusive, filter(has_upper_bound, rngs)) || throw(ArgumentError("OSV schema doesn't support mixed inclusive/exclusive upper bounds"))
    return collect(Iterators.flatten(osv_events(rng) for rng in sort(rngs)))
end
function osv_events(rng::VersionRange)
    events = []
    rng.lbinclusive || throw(ArgumentError("OSV schema doesn't support exclusive lower bounds; they must be normalized to the (inclusive) first-introduced version"))
    push!(events, Dict("introduced"=>has_lower_bound(rng) ? string(rng.lb) : "0"))
    if has_upper_bound(rng)
        if rng.ubinclusive
            push!(events, Dict("last_affected"=>string(rng.ub)))
        else
            push!(events, Dict("fixed" => string(rng.ub)))
        end
    end # Otherwise we lean on the implicit "limit" = "*" event
    return events
end

# Truncate `flat` to at most `limit` characters, backing the cut off so it
# never splits a word or an inline `code span`, and append "..."
function truncate_at_boundary(flat, limit=100)
    length(flat) <= limit && return flat
    cut = nextind(flat, 0, limit)
    # Don't end inside a `code span`: with an odd number of backticks before
    # the cut, we're mid-span, so back off to just before its opening backtick
    if isodd(count(==('`'), SubString(flat, 1, cut)))
        op = findprev('`', flat, cut)
        op !== nothing && op > 1 && (cut = prevind(flat, op))
    end
    # Don't end mid-word: back off to the last space before the cut
    nxt = nextind(flat, cut)
    if nxt <= lastindex(flat) && flat[nxt] != ' '
        sp = findprev(' ', flat, cut)
        sp !== nothing && sp > 1 && (cut = prevind(flat, sp))
    end
    return string(rstrip(SubString(flat, 1, cut)), "...")
end

function extract_summary(description)
    N = lastindex(description)
    double_newline = something(findfirst("\n\n", description), N:N)[1]
    if double_newline < 100
        return strip(chopprefix(description[1:double_newline], r"^#+"))
    end

    flat_description = replace(description, r"\s+"=>" ")
    summary_end = findfirst(". ", flat_description)
    if summary_end !== nothing && summary_end[1] < 100
        sentence = flat_description[1:prevind(flat_description, summary_end[1])]
        # A ". " inside a `code span` isn't a sentence end; fall through if so
        iseven(count(==('`'), sentence)) && return sentence
    end
    return truncate_at_boundary(flat_description, 100)
end

function get_registry(reg=Registry.RegistrySpec(name="General", uuid = "23338594-aafe-5451-b93e-139f81909106"); depot=Pkg.depots1())
    name = joinpath(depot, "registries", reg.name)
    if !ispath(name) && !ispath(name * ".toml")
        Registry.add([reg]; depot)
    end
    if !ispath(name)
        name = name * ".toml"
    end
    ispath(name) || error("Registry $name not found")
    return Registry.RegistryInstance(name)
end

# Pkg 1.13 changed `registry_info(pkg)` to `registry_info(registry, pkg)`
pkg_registry_info(reg, pkgentry) = applicable(Registry.registry_info, reg, pkgentry) ?
    Registry.registry_info(reg, pkgentry) : Registry.registry_info(pkgentry)

function registry_repositories(reg=get_registry())
    repos = Dict{Base.UUID, String}()
    for (uuid, pkgentry) in reg
        repo = pkg_registry_info(reg, pkgentry).repo
        isnothing(repo) && continue
        repos[uuid] = repo
    end
    return repos
end

function uuids_from_name(name, reg=get_registry())
    name == "julia" && return Base.UUID[]
    Registry.uuids_from_name(reg, string(name))
end
registry_has_package(name, reg=get_registry()) = !isempty(uuids_from_name(name, reg))

available_versions_for_uuid(uuid) = available_versions_for_uuid(Base.UUID(uuid))
function available_versions_for_uuid(uuid::Base.UUID, reg=get_registry())
    version_info = pkg_registry_info(reg, reg[uuid]).version_info
    return sort([version for (version, info) in version_info if !info.yanked])
end

function untar_readmes(tar_gz::AbstractString)
    data = String[]
    buf = Vector{UInt8}(undef, Tar.DEFAULT_BUFFER_SIZE)
    io = IOBuffer()
    open(tar_gz) do compressed_tar
        tar = GzipDecompressorStream(compressed_tar)
        Tar.read_tarball(x->contains(lowercase(x.path), "readme"), tar; buf=buf) do hdr, _
            if hdr.type == :file
                Tar.read_data(tar, io; size=hdr.size, buf=buf)
                push!(data, String(take!(io)))
            end
        end
    end
    return join(data, "\n")
end

function readme_for_pkg(name, uuid, version; reg=get_registry())
    # We intentionally side-step the package resolver here, but still lean on the Pkg server
    tree_hash = reg[uuid].info.version_info[version].git_tree_sha1
    server, _ = Registry.pkg_server_registry_info()
    tarball = download("$server/package/$uuid/$tree_hash")
    return untar_readmes(tarball)
end

# The two primary datastructures for connecting packages with upstream projects

const PACKAGE_COMPONENTS = Ref{Dict{String,Any}}()
# (package, project) => package version => the upstream versions Repology only guessed (`provenance = "heuristic"`)
const HEURISTIC_COMPONENTS = Ref{Dict{Tuple{String,String},Dict{String,Set{String}}}}()
function package_components()
    isassigned(PACKAGE_COMPONENTS) && return PACKAGE_COMPONENTS[]
    heuristics = Dict{Tuple{String,String},Dict{String,Set{String}}}()
    pkg_version_upstream = Dict{String, Any}()
    for (pkg, pkgmeta) in GeneralMetadata.metadata()
        pkg_version_upstream[pkg] = OrderedDict{String, Any}()
        for (v, vmeta) in sort(OrderedDict(pkgmeta), by=VersionNumber)
            if !haskey(vmeta, "artifact_urls")
                pkg_version_upstream[pkg][v] = DefaultDict(missing)
            elseif isempty(vmeta["artifact_urls"])
                pkg_version_upstream[pkg][v] = DefaultDict(nothing)
            elseif !haskey(vmeta, "artifact_metadata") || isempty(vmeta["artifact_metadata"])
                pkg_version_upstream[pkg][v] = DefaultDict(missing)
            else
                unknowns = if Set(vmeta["artifact_urls"]) == Set(Iterators.flatten(get.(vmeta["artifact_metadata"], "artifact_urls", [[]]))) &&
                    all(x->haskey(x, "sources"), vmeta["artifact_metadata"]) && all(x->haskey(x, "upstream"), Iterators.flatten(get.(vmeta["artifact_metadata"], "sources", [[]])))
                    nothing
                else
                    missing
                end
                upstream_proj_info = filter(!isempty, [get(src, "upstream", Dict()) for src in
                    Iterators.flatten(get(am, "sources", []) for am in get(vmeta, "artifact_metadata", []))])
                d = DefaultDict(unknowns)
                for proj_name in unique(v["project"] for v in upstream_proj_info)
                    d[proj_name] = unique(get(pi, "version", "*") for pi in upstream_proj_info if get(pi, "project", "") == proj_name)
                end
                pkg_version_upstream[pkg][v] = d
                for proj_name in keys(d)
                    infos = filter(pi -> get(pi, "project", "") == proj_name && haskey(pi, "version"), upstream_proj_info)
                    is_guess(pi) = get(pi, "provenance", "") == "heuristic"
                    # A version also identified by a non-heuristic source isn't a guess
                    guessed = setdiff(Set(pi["version"] for pi in infos if is_guess(pi)), (pi["version"] for pi in infos if !is_guess(pi)))
                    isempty(guessed) || (get!(Dict{String,Set{String}}, heuristics, (pkg, proj_name))[v] = guessed)
                end
            end
        end
    end
    HEURISTIC_COMPONENTS[] = heuristics
    return PACKAGE_COMPONENTS[] = pkg_version_upstream
end

const UPSTREAM_PROJECTS = Ref{Dict{String,Any}}()
function upstream_projects()
    isassigned(UPSTREAM_PROJECTS) && return UPSTREAM_PROJECTS[]
    info = Repology.cpe_data()
    projects = Set(chopprefix(x, "repology.org/project/") for x in
        Iterators.flatmap(keys, Iterators.flatmap(values, values(package_components())))
        if startswith(x, "repology.org/project/"))
    relevant_info = filter(in(projects)∘first, info)
    return UPSTREAM_PROJECTS[] = Dict{String,Any}(string("repology.org/project/", k)=>v for (k,v) in relevant_info)
end

# A computed dictionary that maps a (vendor, product) tuple to known upstream project names
const UPSTREAM_PROJECTS_BY_VENDOR_PRODUCT = Ref{Dict{Tuple{String,String}, Vector{String}}}()
function upstream_projects_by_vendor_product(vendor, product)
    if !isassigned(UPSTREAM_PROJECTS_BY_VENDOR_PRODUCT)
        d = Dict{Tuple{String,String}, Vector{String}}()
        for (project, cpes) in upstream_projects()
            for cpe in cpes
                v, p = split(cpe, ":", limit=2)
                union!(get!(Vector{String}, d, (lowercase(v),lowercase(p))), (project,))
            end
        end
        UPSTREAM_PROJECTS_BY_VENDOR_PRODUCT[] = d
    end
    return get(UPSTREAM_PROJECTS_BY_VENDOR_PRODUCT[], (lowercase(vendor),lowercase(product)), String[])
end
function upstream_projects_by_cpe(vendorproduct)
    parts = split(vendorproduct, ":", limit=2)
    # These identifiers now round-trip through hand-editable advisory files; be explicit about the format
    length(parts) == 2 || throw(ArgumentError("expected a \"vendor:product\"-style identifier, got $(repr(vendorproduct))"))
    return upstream_projects_by_vendor_product(parts...)
end

# Maps each upstream project name to the packages that provide it
const PACKAGES_WITH_PROJECT = Ref{Dict{String, Vector{String}}}()
function packages_with_project(proj)
    if !isassigned(PACKAGES_WITH_PROJECT)
        d = Dict{String, Vector{String}}()
        for (pkgname, versioninfo) in package_components(), verinfo in values(versioninfo)
            for project in keys(verinfo)
                pkgs = get!(Vector{String}, d, project)
                pkgname in pkgs || push!(pkgs, pkgname)
            end
        end
        PACKAGES_WITH_PROJECT[] = d
    end
    return get(PACKAGES_WITH_PROJECT[], proj, String[])
end

"""
    packages_with_upstream_component(vendor_product)

Return the Julia packages whose artifacts provide the upstream component identified by the
CPE-like `"vendor:product"` string, as computed from GeneralMetadata's component tracking.
A malformed identifier simply maps to no packages, so reports and recipe updates skip it
rather than erroring on a hand-edited advisory file.
"""
function packages_with_upstream_component(vendor_product)
    contains(vendor_product, ":") || return String[]
    return unique!(reduce(vcat, packages_with_project.(upstream_projects_by_cpe(vendor_product)); init=String[]))
end

function upstream_projects_for_package(pkg)
    return Set(Iterators.flatten(keys(verinfo) for (_, verinfo) in get(package_components(), pkg, Dict())))
end

function vendor_products_for_project(proj)
    return unique(split(cpe, ":", limit=2) for cpe in get(upstream_projects(), proj, String[]))
end

"Map each version of `pkg` to its `proj` versions that are only heuristic guesses from source URLs"
heuristic_versions(pkg, proj) = (package_components(); get(HEURISTIC_COMPONENTS[], (pkg, proj), Dict{String,Set{String}}()))

function package_project_version_map(pkg, proj)
    d = OrderedDict{String,Any}()
    for (v, components) in package_components()[pkg]
        d[v] = components[proj]
    end
    return d
end

"""
    convert_versions(pkg_project_map, vulnerable_range)

Convert the vulnerable range from an upstream project's version numbers to the Julia packages,
using the pkg_project_map. Upstream versions are ordered by the versioning scheme of the
project the range's bounds were parsed with (see [`VersionString`](@ref)), if any.

In practice, this uses the GeneralMetadata.jl's `package_components.toml` table and a vulnerable range from an upstream advisory.

Unknown component versions — those identified by "*" or missing — intentionally have an asymmetric behavior, depending upon the known
versions around it.
  - If the "*" is not followed by any newer versions with known values, it matches all versions (including those less than a previous version, if any)
  - Otherwise, the "*" is bounded by the known versions around it
"""
function convert_versions(pkg_project_map, vulnerable_range)
    # Upstream versions are compared with the versioning scheme of the range's project
    project = version_project(vulnerable_range)
    # Standardize to VersionNumber => Union{Nothing,Missing,Vector{VersionString}} pairs:
    versionmap = sort([VersionNumber(k) =>
            isnothing(v) || (v isa AbstractVector && isempty(v)) ? nothing :
            ismissing(v) || v == "*" || (v isa AbstractVector && "*" in v) ? missing :
            v isa AbstractString ? [VersionString(v, project)] :
            v isa AbstractVector ? VersionString.(v, project) :
            error("unsupported values of type $(typeof(v)) in pkg_project_map")
        for (k,v) in pkg_project_map], by=first)
    # An upstream version whose form the project's versioning scheme can't order (like 1.2-3 without a known
    # meaning for the hyphen) is unknown. Ambiguous range bounds (like CVE-style 25.0.0+rust) fall back to VersionString.
    unorderable(v) = !isnothing(project) && isnothing(Repology.vercmp(project, v.str, v.str))
    # Like a "*" among a release's platform versions, any unorderable one makes the whole release unknown
    versionmap = [k => (v isa AbstractVector && any(unorderable, v) ? missing : v) for (k, v) in versionmap]

    versions = VersionRange{VersionNumber}[]
    # Now walk through the Julia package's versions and push all applicable (potentially disjoint) ranges of versions
    #
    # There are two hard things we need to support in the pkg_project_map:
    #   * Unknown versions are marked by "*" or missing — we assume they're any versions between the known bounds
    #   * There may be more than one upstream version on varying platforms. It may be String or String[]
    #   * There may be versions for which we know we don't include the vulnerable component at all; those are nothing

    # As a first step, we remove all old versions with incomplete/missing information from
    # consideration. This prevents us from marking 30-year-old advisories as vulnerable
    first_known = findfirst(!ismissing∘last, versionmap)
    deleteat!(versionmap, 1:something(first_known,lastindex(versionmap)+1)-1)
    isempty(versionmap) && return [VersionRange{VersionNumber}("*")]

    range_start = isnothing(versionmap[1][2]) || !any(in(vulnerable_range), versionmap[1][2]) ? nothing : typemin(VersionNumber)
    last_vulnerable = nothing
    last_known_ver = isnothing(versionmap[1][2]) ? typemin(VersionString) : minimum(versionmap[1][2])
    last_unknown = nothing
    skipped_unknowns = false
    for (pkgver, ver) in versionmap
        # Gather up sequential missing segments to cover their bounds
        if ismissing(ver)
            range_start = something(range_start, pkgver)
            last_unknown = pkgver
            skipped_unknowns = true
            continue
        end
        # Some package versions may contain multiple (or no) upstream versions; it's helpful to have a single endpoint value:
        ver_lb = isnothing(ver) ? last_known_ver : minimum(ver)
        ver_ub = isnothing(ver) ? typemax(VersionString) : maximum(ver)

        # Now if we skipped unknowns we check if the range between its known endpoints overlaps with the vulnerable range
        if skipped_unknowns && overlaps(vulnerable_range, VersionRange(last_known_ver, ver_ub, true, false))
            last_vulnerable = last_unknown
        end

        if !isnothing(ver) && any(in(vulnerable_range), ver)
            # This version is vulnerable, so we start/continue a range segment
            range_start = something(range_start, pkgver)
            last_vulnerable = pkgver
        else
            # Not vulnerable; close the vulnerable range here (if one exists)
            if range_start !== nothing && last_vulnerable !== nothing
                push!(versions, VersionRange(range_start, pkgver, true, false))
            end
            range_start = last_vulnerable = nothing
        end
        last_known_ver = ver_lb
        skipped_unknowns = false
    end
    if (range_start !== nothing && last_vulnerable !== nothing) ||
        (skipped_unknowns && overlaps(vulnerable_range, VersionRange(last_known_ver, typemax(VersionString), false, true)))
        push!(versions, VersionRange(range_start, v"∞", true, true))
    end
    versions
end

"""
    affected_julia_packages(description, vendorproductversions)

Given some advisory's description an an array of 3-tuples (vendor, product, versionrange)
for which the vulnerability applies, return a named tuple `(; affected, upstreams)` with the
vector of the corresponding Julia `PackageVulnerability`s and a `"vendor:product" => ranges`
dict of the tracked upstream components that identified them (for the importing source's
`affected` field). `upstreams` is empty when the advisory names the Julia packages directly,
which is also how the importers decide whether the source ids are `upstream` ids or `aliases`.
"""
function affected_julia_packages(description, vendorproductversions)
    pkgs = DefaultDict{String, Any}(()->DefaultDict{String, Any}(()->OrderedDict{String, Any}()))
    # There are four reasons why this might return a ["*"] range
    # 1. That's the correct answer
    # 2. It's pessimistically returned because we failed to parse the versions reported in the advisory
    # 3. It's pessimistically returned because we failed to match a mentioned Julia package to a product
    # 4. The upstream component version is unknown — itself a "*" — at the latest Julia package version
    julia_like_pkgs_mentioned = union((m.captures[1] for m in eachmatch(r"\b(\w+)\.jl\b", description)),
                                      (m.captures[1]*"_jll" for m in eachmatch(r"\b(\w+)_jll\b", description)))
    jlpkgs_mentioned = filter(registry_has_package, julia_like_pkgs_mentioned)
    found_match = false
    advisory_type = nothing
    for (vendor, product, version) in unique(vendorproductversions)
        # First check for a known **NON-JULIA-PACKAGE** CPE:
        upstream_projects = upstream_projects_by_vendor_product(vendor, product)
        if !isempty(upstream_projects)
            # We have an upstream component! Compute the remapped version range if we can.
            found_match = true
            for matched_project in upstream_projects
                matched_pkgs = packages_with_project(matched_project)
                r = tryparse(VersionRange, version; project=chopprefix(matched_project, "repology.org/project/"))
                for pkg in matched_pkgs
                    pkgs[pkg]["$vendor:$product"][version] = isnothing(r) ?
                        [VersionRange{VersionNumber}("*")] : convert_versions(package_project_version_map(pkg, matched_project), r)
                end
                isnothing(advisory_type) || @assert(advisory_type == "upstream", "advisory matches the upstream component $matched_project ($vendor:$product), but it also directly lists Julia packages")
                advisory_type = "upstream"
            end
        else
            if (contains(lowercase(vendor), "julia") || endswith(product, ".jl")) && registry_has_package(chopsuffix(product, ".jl"))
                # A vendor or package _looks_ really julia-ish and is in the registry
                found_match = true
                r = tryparse(VersionRange{VersionNumber}, version)
                pkg = chopsuffix(product, ".jl")
                pkgs[pkg]["$vendor:$product"][version] = [something(r, VersionRange{VersionNumber}("*"))]
                isnothing(advisory_type) || @assert(advisory_type == "alias", "advisory directly lists $pkg, but it also finds upstream components")
                advisory_type = "alias"
            elseif !isempty(jlpkgs_mentioned)
                # There are packages mentioned in the description! First look for a possible match against the given product
                for pkg in jlpkgs_mentioned
                    pkg == chopsuffix(product, ".jl") || continue
                    found_match = true
                    r = tryparse(VersionRange{VersionNumber}, version)
                    pkgs[pkg]["$vendor:$product"][version] = [something(r, VersionRange{VersionNumber}("*"))]
                    isnothing(advisory_type) || @assert(advisory_type == "alias", "advisory directly lists $pkg, but it also finds upstream components")
                    advisory_type = "alias"
                    break
                end
            end
        end
    end
    vulns = PackageVulnerability[]
    for (pkg, mapping) in pkgs
        push!(vulns, PackageVulnerability(pkg,
            merge_ranges(sort(collect(Iterators.flatten(v for (proj,map) in mapping for (_,v) in map))))))
    end
    if !found_match && !isempty(jlpkgs_mentioned)
        # We didn't connect any vendor/product pair with a Julia package, but there are some mentioned.
        # TODO: this could potentially do better by trying to correlate the listed versions against
        # the registered ones, but this is quite the rare case and not worth worrying too much about
        @warn "failed to match the mentioned packages to a product with a version"
        @warn "assuming that all mentioned products are vulnerable at all versions"
        append!(vulns, [PackageVulnerability(pkg, [VersionRange{VersionNumber}("*")]) for pkg in jlpkgs_mentioned])
    end
    # Record the originating upstream component ranges, verbatim
    upstreams = Dict{String, Vector{String}}()
    if advisory_type == "upstream"
        for (pkg, mapping) in pkgs, (cpe, conversions) in mapping
            union!(get!(Vector{String}, upstreams, cpe), keys(conversions))
        end
    end
    return (; affected=vulns, upstreams)
end

# TODO: use the above Pkg machinery for this, too
const ALL_PKGS = Pair{String,String}[]
function all_pkgs(toml_urls = [("JuliaRegistries", "General", "Registry.toml")])
    if isempty(ALL_PKGS)
        # Combine three sources: current Julia's stdlib, HistoricalStdlibs, and the passed registry/registries
        pkgs = [first(info)=>string(uuid) for (uuid, info) in Pkg.Types.stdlibs()]
        for (_, stdlibs) in HistoricalStdlibVersions.STDLIBS_BY_VERSION
            append!(pkgs, [info.name=>string(uuid) for (uuid, info) in stdlibs])
        end
        for (owner, repo, path) in toml_urls
            registry = TOML.parse(GitHub.fetch_file(owner, repo, path; ref=nothing))
            if haskey(registry, "packages")
                append!(pkgs, [info["name"]=>uuid for (uuid, info) in registry["packages"]])
            elseif haskey(registry, "deps")
                append!(pkgs, registry["deps"])
            else
                error("Unexpected Pkg toml found at github.com/$owner/$repo/$path")
            end
        end
        append!(ALL_PKGS, unique!(sort!(pkgs)))
    end
    return ALL_PKGS
end
function get_uuids_in_general_stdlib(pkgname)
    pkgs = all_pkgs()
    idxs = searchsorted(pkgs, pkgname=>"", by=first)
    return last.(getindex.((pkgs,), idxs))
end
function all_jlls()
    pkgs = all_pkgs()
    filter(endswith("_jll")∘first, pkgs)
end
"""
    find_existing_jlsec(id, aliases=String[])

Given an advisory id and an (optional) list of its own aliases, return the published
JLSEC advisory corresponding to it or nothing none correspond.
"""
function find_existing_jlsec(id, aliases=String[]; path=joinpath(@__DIR__, "..", "advisories", "published"))
    startswith(id, string(PREFIX, "-2")) && return fetch_advisory(id) # lol y3k problems
    isdir(path) || return nothing
    ids = Set(Iterators.flatten(([id], aliases)))
    @debug "looking for $ids in existing jlsecs"
    index = published_alias_index(path)
    # Prefer the first match in walk order, as a scan through the files would
    matches = [index[alias] for alias in ids if haskey(index, alias)]
    isempty(matches) && return nothing
    (_, file, alias) = minimum(matches)
    @info "found $alias"
    return parsefile(file)
end

# Every id, alias, and upstream of the published advisories under a path, mapped to the
# (walk order, file, matched id) where it's first found. Searches look up thousands of
# advisories, so the files are parsed once and parsed again only when one changes.
const PUBLISHED_ALIAS_INDEX = Dict{String, Tuple{Any, Dict{String, Tuple{Int, String, String}}}}()
function published_alias_index(path)
    files = [joinpath(root, file) for (root, _, fs) in walkdir(path) for file in fs if is_jlsec_advisory_path(joinpath(root, file))]
    stamp = (files, maximum(mtime, files; init=0.0))
    cached = get(PUBLISHED_ALIAS_INDEX, path, nothing)
    !isnothing(cached) && first(cached) == stamp && return last(cached)
    index = Dict{String, Tuple{Int, String, String}}()
    for (i, file) in enumerate(files)
        candidate = parsefile(file)
        for alias in Iterators.flatten(([candidate.id], candidate.aliases, candidate.upstream))
            haskey(index, alias) || (index[alias] = (i, file, alias))
        end
    end
    PUBLISHED_ALIAS_INDEX[path] = (stamp, index)
    return index
end

"""
    is_jlsec_advisory_path_path(path)

Given a path, do a simple check to see if it looks like a JLSEC advisory
"""
function is_jlsec_advisory_path(path)
    file, ext = splitext(basename(path))
    return startswith(file, PREFIX) && ext == ".md"
end

function bump_all_modified_timestamps!(path=joinpath(@__DIR__, "..", "advisories", "published"))
    n = 0
    for (root, _, files) in walkdir(path)
        for file in joinpath.(root, files)
            is_jlsec_advisory_path(file) || continue
            adv = SecurityAdvisories.parsefile(file)
            adv.modified = Dates.now(Dates.UTC)
            open(file, "w") do io
                SecurityAdvisories.print(io, adv)
            end
            n+=1
        end
    end
    return n
end

"""
    fetch_updates_for_all_advisories!(; path, reset_fields)

Given a path to a directory of published advisories, fetch updates for all advisories that have jlsec_sources and update them in place.

This uses the originally published JLSEC as the starting point when the updates are `combine`d; to ensure a particular field is clobbered
you can pass it in `reset_fields`. When `reset_fields` is provided, only those fields are considered when looking to see if an update is
significant enough to warrant an update.
"""
function fetch_updates_for_all_advisories!(; path=joinpath(@__DIR__, "..", "advisories", "published"), reset_fields = Symbol[])
    n = 0
    for (root, _, files) in walkdir(path)
        for file in joinpath.(root, files)
            is_jlsec_advisory_path(file) || continue
            adv = SecurityAdvisories.parsefile(file)
            isempty(adv.jlsec_sources) && continue
            new_adv = fetch_updates(adv; reset_fields)
            # If we reset fields, only update if _those_ fields are the ones that meaningfully changed
            if !isempty(reset_fields)
                Advisory(id=adv.id; (f=>getfield(adv, f) for f in reset_fields)...) ≈ Advisory(id=new_adv.id; (f=>getfield(new_adv, f) for f in reset_fields)...) && continue
            else
                new_adv ≈ adv && continue
            end
            open(file, "w") do io
                SecurityAdvisories.print(io, new_adv)
            end
            n+=1
        end
    end
    return n
end


function fetch_advisory(advisory_id)
    if startswith(advisory_id, "JLSEC-")
        return parsefile(joinpath(@__DIR__, "..", "advisories", "published", split(advisory_id, "-")[2], advisory_id * ".md"))
    elseif startswith(advisory_id, "CVE-")
        vuln = NVD.fetch_cve(advisory_id)
        return NVD.advisory(vuln)
    elseif startswith(advisory_id, "EUVD-")
        vuln = EUVD.fetch_enisa(advisory_id)
        return EUVD.advisory(vuln)
    elseif endswith(advisory_id, r"GHSA-\w{4}-\w{4}-\w{4}")
        vuln = GitHub.fetch_ghsa(advisory_id)
        return GitHub.advisory(vuln)
    else
        throw(ArgumentError("unknown advisory: $advisory_id"))
    end
end

function fetch_product_matches(vendor, product)
    cpe = "cpe:2.3:a:$vendor:$product"
    nvds = NVD.fetch_cpe_matches(cpe)
    @info "got $(length(nvds)) advisories from NVD"
    euvds = EUVD.fetch_product_matches(vendor, product)
    @info "got $(length(euvds)) advisories from EUVD"
    return nvds, euvds
end

function fetch_package_matches(pkg)
    return fetch_combinations(vcat(
        GitHub.advisory.(GitHub.fetch_package_advisories(pkg)),
        NVD.advisory.(NVD.fetch_keyword_matches(pkg * ".jl")),
        # EUVD is disabled because its API rate limits are too severe to reliably ping for every package (when we know there are almost no hits)
        # unique(x->x.id, Iterators.flatten((EUVD.advisory.(EUVD.fetch_keyword_matches(pkg * ".jl")), EUVD.advisory.(EUVD.fetch_product_matches("", pkg*".jl"))))),
    ))
end

function fetch_component_matches(proj)
    vps = vendor_products_for_project(proj)
    nvds = unique(x->x.cve.id, Iterators.flatten(NVD.fetch_cpe_matches("cpe:2.3:a:$vendor:$product") for (vendor, product) in vps))
    euvds = unique(x->x.id, Iterators.flatten(EUVD.fetch_product_matches(vendor, product) for (vendor, product) in vps))

    return fetch_combinations(vcat(NVD.advisory.(nvds), EUVD.advisory.(euvds)))
end

"""
    fetch_recent_advisories(; since)

The upstream advisories that changed after `since`: modifications in GHSA and NVD, but only
newly published advisories in EUVD (its API cannot filter by modification date). These are
imported individually, without combining their aliases across the databases.
"""
function fetch_recent_advisories(; since::Dates.DateTime)
    ghsas = @async GitHub.fetch_advisories(since)
    nvds = @async NVD.fetch_nvd_vulnerabilities(since)
    euvds = @async EUVD.fetch_vulnerabilities(since)
    advisories = Advisory[]
    for (mod, vulns) in ((GitHub, fetch(ghsas)), (NVD, fetch(nvds)), (EUVD, fetch(euvds)))
        for vuln in vulns
            try
                push!(advisories, mod.advisory(vuln))
            catch ex
                @error "Error importing a $(nameof(mod)) advisory" ex
            end
        end
    end
    return advisories
end

# A package's most recent version registration date, per GeneralMetadata
last_registered(pkginfo) = maximum(v->get(v, "registered", typemin(Dates.DateTime)), values(pkginfo))

const LAST_REGISTERED = Ref{Dict{String, Dates.DateTime}}()
"""
    package_last_registered(pkg)

The date of `pkg`'s most recent version registration per GeneralMetadata, or `nothing` if
GeneralMetadata doesn't know the package. The dates are read once and cached.
"""
function package_last_registered(pkg)
    isassigned(LAST_REGISTERED) || (LAST_REGISTERED[] = Dict(pkg => last_registered(info) for (pkg, info) in GeneralMetadata.metadata()))
    return get(LAST_REGISTERED[], pkg, nothing)
end

"""
    packages_updated_since(since)

Return the names of the packages with at least one version registered after `since`,
per GeneralMetadata's registration dates.
"""
function packages_updated_since(since::Dates.DateTime)
    return [pkg for (pkg, info) in GeneralMetadata.metadata() if last_registered(info) > since]
end

"""
    packages_metadata_changed_since(since; repo, metadata)

Return packages in the loaded metadata whose TOML files were added or modified on
the checkout's first-parent history after `since`, using committer dates.
"""
function packages_metadata_changed_since(since::Dates.DateTime; repo=pkgdir(GeneralMetadata), metadata=GeneralMetadata.metadata())
    git = `git -C $repo`
    if !ispath(joinpath(repo, ".git")) || readchomp(`$git rev-parse --is-shallow-repository`) == "true"
        @warn "GeneralMetadata has no full Git history; using package registration dates instead"
        return sort!(packages_updated_since(since))
    end
    # Git's date filter includes the cutoff second; start at the next whole second.
    cutoff = floor(Int, Dates.datetime2unix(since)) + 1
    paths = read(`$git -c log.showRoot=true log --first-parent --diff-merges=first-parent --since-as-filter=@$cutoff --no-renames --diff-filter=AM --format= --name-only -z HEAD -- metadata/`, String)
    packages = Set{String}()
    for path in split(paths, '\0'; keepempty=false)
        m = match(r"\Ametadata/[^/]/([^/]+)\.toml\z", path)
        isnothing(m) && continue
        pkg = only(m.captures)
        haskey(metadata, pkg) && push!(packages, pkg)
    end
    return sort!(collect(packages))
end

"""
    search_targets(advisory) -> (; packages, projects)
    search_targets(advisories) -> (; packages, projects)

The searches that own an advisory (or a batch of them), sorted: those that would flesh each
out into a complete pull request. A direct advisory belongs to the package searches of the packages it
names, and an upstream advisory to the component searches of the projects (like
`repology.org/project/curl`) of the components that identified it.
"""
function search_targets(adv)
    is_direct(adv) && return (; packages=sort!(unique(vulnerable_packages(adv))), projects=String[])
    projects = String[proj for src in adv.jlsec_sources for (vp, _) in src.affected
        if contains(vp, ":") for proj in upstream_projects_by_cpe(vp)]
    return (; packages=String[], projects=sort!(unique!(projects)))
end
function search_targets(advisories::AbstractVector)
    targets = search_targets.(advisories)
    return (; packages=sort!(unique(Iterators.flatmap(t -> t.packages, targets))),
              projects=sort!(unique(Iterators.flatmap(t -> t.projects, targets))))
end

"""
    owns(target, advisory)

Whether the package or upstream project `target` (see [`search_targets`](@ref)) owns the `advisory`.
"""
owns(target, adv) = let (; packages, projects) = search_targets(adv)
    target in packages || target in projects
end

"""
    pending_search_branches()

The branch names of jlsec-bot's pending pull requests: the packages and upstream projects
whose searches already await review.
"""
function pending_search_branches()
    url = "$(GitHub.GITHUB_API_BASE)/repos/JuliaLang/SecurityAdvisories.jl/pulls?state=open&per_page=100"
    prs = GitHub.fetch_all_pages(url, GitHub.build_headers())
    # A pull request's head repository is null once its fork is deleted
    from_bot(pr) = (repo = pr["head"]["repo"]; !isnothing(repo) && repo["full_name"] == "jlsec-bot/SecurityAdvisories.jl")
    return Set(String(pr["head"]["ref"]) for pr in prs if from_bot(pr))
end

"""
    fetch_combinations(batch)

Given a batch of advisories that have been grabbed from various sources, fetch any missing aliases and combine them

Note that these _must_ be advisories imported from databases and they _must_ not have been combined yet

This is valuable because some databases are better at searching (e.g., EUVD), whereas others typically have better data (e.g., GHSA & NVD)
"""
function fetch_combinations(batch)
    # These advisories haven't been combined yet, so they only have one source
    sources = Dict{String, Advisory}(srcid(a) => a for a in batch)

    # First gather all IDs referenced by the advisories in the batch and add missing ones
    known_ids = Set{String}(Iterators.flatten((Iterators.flatten(a.aliases for a in batch), Iterators.flatten(a.upstream for a in batch))))
    while !isempty(known_ids)
        id = pop!(known_ids)
        if !any(k -> unscoped_id(k) == unscoped_id(id), keys(sources))
            try
                # This may fail, most notably if we got a repository GHSA that's not in the global GHSA DB
                # or an ID from a database that we don't yet support fetching from. That's ok; it'll still appear
                # as an alias but we won't attempt importing it
                sources[id] = fetch_advisory(id)
                # Add these new advisory's aliases to potentially check, too
                union!(known_ids, Set(sources[id].aliases), Set(sources[id].upstream))
            catch ex
                @info "got $(typeof(ex)) when trying to fetch $id; skipping it" ex
            end
        end
    end

    # This is a little tricky because alias information is not bidirectional and
    # only GHSAs and EUVDs will have any alias information at all. It's also tricky
    # because knowing whether a given advisory is an alias or upstream is not known
    # until they've matched against a Julia package.
    alias_sets = Set{String}[]
    for (id, adv) in sources
        id in keys(sources) || continue
        idx = findfirst(x->any(in(x), adv.aliases), alias_sets)
        if !isnothing(idx)
            union!(alias_sets[idx], adv.aliases)
        elseif !isempty(adv.aliases)
            push!(alias_sets, Set(adv.aliases))
        end

        idx = findfirst(x->any(in(x), adv.upstream), alias_sets)
        if !isnothing(idx)
            union!(alias_sets[idx], adv.upstream)
        elseif !isempty(adv.upstream)
            push!(alias_sets, Set(adv.upstream))
        end
    end

    advisories = Advisory[]
    for alias_set in alias_sets
        # Now combine the advisories within each alias set into a single advisory in our preferred order
        # Note that we may not have fetched an advisory for all the aliases, and that repo-scoped
        # source ids (owner/repo/GHSA-xxxx) match their plain GHSA aliases
        ids = sort(filter(id -> any(a -> unscoped_id(a) == unscoped_id(id), alias_set), collect(keys(sources))), by=preferred_id_sort)
        if isempty(ids)
            @warn "no fetched advisories correspond to an alias set; skipping it" alias_set
            continue
        end
        start_id = popfirst!(ids)
        advisory = sources[start_id]
        for id in ids
            @info "combining $id into $start_id"
            advisory = combine(advisory, sources[id])
        end
        push!(advisories, advisory)
    end
    # The alias sets should be disjoint, but combine any advisories that turn out to be aliases anyway
    n_sets = length(advisories)
    combine_aliases!(advisories)
    length(advisories) < n_sets && @warn "combined $(n_sets - length(advisories)) advisories through alias information!"
    return advisories
end

"""
    strip_reviewed!(advisory)

Remove the assessments that a human already reviewed: those rejected in
`advisories/rejected.toml` (see [`strip_rejected!`](@ref)) and the upstream claims that its
existing JLSEC advisory overrides (see [`drop_overridden_affected!`](@ref)), unless versions
registered since the existing advisory was last modified have made those overrides stale (see
[`stale_override_packages`](@ref)).
"""
function strip_reviewed!(advisory)
    strip_rejected!(advisory)
    existing = find_existing_jlsec(advisory.id, vcat(advisory.upstream, advisory.aliases))
    isnothing(existing) || drop_overridden_affected!(advisory, active_overridden_affected(existing))
    return advisory
end

"""
    is_relevant(advisory)

Whether an advisory is worth suggesting: published since Julia 1.0 and either new — valid
and still vulnerable after [`strip_reviewed!`](@ref) — or a material update to its existing
JLSEC advisory (new packages, additional upper bounds, or no longer valid).
"""
function is_relevant(advisory)
    existing = find_existing_jlsec(advisory.id, vcat(advisory.upstream, advisory.aliases))
    pkgs = vulnerable_packages(advisory)
    vuln_with_upper_bound(x) = has_upper_bound(x) && is_vulnerable(x)
    published = [x.published for x in advisory.jlsec_sources if !isnothing(x.published)]
    return (isempty(published) || minimum(published) > Dates.Date(2018,8,8)) && # only consider advisories since Julia 1.0
        (!isnothing(existing) ? (
            # An update to an existing advisory; only suggest it if the new one:
            !isempty(setdiff(pkgs, vulnerable_packages(existing))) || # contains new packages
            count(vuln_with_upper_bound, advisory.affected) > count(vuln_with_upper_bound, existing.affected) || # sets additional upper bounds
            (!is_valid(advisory) && is_valid(existing)) # or is no longer valid
        ) : (
            # A new advisory; suggest it if it's both valid and still contains some
            # vulnerable range after stripping reviewed-and-rejected assessments
            (is_valid(advisory) && is_vulnerable(advisory))
        ))
end

# Strip the reviewed assessments, then keep the relevant advisories
function filter_relevant!(advisories)
    foreach(strip_reviewed!, advisories)
    return filter!(is_relevant, advisories)
end

"""
    search_package(pkg, matches=fetch_package_matches(pkg))

The relevant advisories against the package `pkg` itself among its `matches` (which are
filtered in place): those on its repository and those mentioning it by name that are
direct advisories naming it. Advisories against the upstream components it bundles are
found by [`search_component`](@ref) instead.
"""
search_package(pkg, matches=fetch_package_matches(pkg)) = filter!(adv -> owns(pkg, adv), filter_relevant!(matches))

"""
    search_component(proj, matches=fetch_component_matches(proj))

The relevant advisories against the components provided by the upstream project `proj` (an
id like `repology.org/project/curl`, as tracked in GeneralMetadata) among its `matches`
(which are filtered in place), naming every package that bundles them.
"""
search_component(proj, matches=fetch_component_matches(proj)) = filter!(adv -> owns(proj, adv), filter_relevant!(matches))
