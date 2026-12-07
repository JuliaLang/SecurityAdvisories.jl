# Search the upstream databases (GHSA, NVD, and EUVD) for advisories and commit each search's
# findings to its own branch for a pull request apiece. The haystack is a comma-separated list
# of items:
#   * an advisory id, which is fetched (with its aliases) and published by itself, on a branch
#     named for it
# The other items each define a set of advisories to consider:
#   * an upstream project id (like `repology.org/project/curl`), whose components' advisories
#     are considered
#   * a package name, whose own advisories are considered — and with `components`, those of
#     every upstream project it bundles
#   * a datetime (like `2026-08-01` or `2026-08-01T12:00:00Z`) or a relative time (like
#     `3 days ago`, or anything else GNU `date -d` accepts), after which the changed upstream
#     advisories are considered, along with those of the packages registered since then (as above,
#     and looking back an extra `GENERAL_METADATA_LAG` to cover GeneralMetadata's publication delay)
# The considered advisories are grouped by the search that owns each and fleshes it out into a
# complete pull request — a package search for the advisories against a Julia package itself,
# or a component search for those against an upstream project, naming every package that
# bundles it — and each group is searched afresh. When filtering, only the relevant considered
# advisories warrant a search, and each search keeps only the relevant advisories it owns.
# Each branch starts from the commit named by the `SEARCH_BASE` environment variable (by
# default the current commit), whose advisories should be the ones searched against.
# The committed branches are described in the JSON list written to the `results` path.
using SecurityAdvisories: SecurityAdvisories, Advisory
using GeneralMetadata: GeneralMetadata
using DataStructures: OrderedDict
using Dates: Dates

# GeneralMetadata publishes registrations in a batch once or twice a day, so a package can
# appear there well after its registration date, outside the window its run searched; packages
# are considered over a longer window to catch them, at the cost of searching some twice
const GENERAL_METADATA_LAG = Dates.Hour(30)

is_advisory_id(s) = startswith(s, "JLSEC") || startswith(s, "CVE") || startswith(s, "EUVD") || endswith(s, r"GHSA-\w{4}-\w{4}-\w{4}")
is_project_id(s) = haskey(SecurityAdvisories.upstream_projects(), s)
is_package_name(s) = haskey(GeneralMetadata.metadata(), s)

"""
    parse_datetime(s) -> Union{Dates.DateTime, Nothing}

Parse an ISO 8601 date or UTC datetime, a relative time like `3 days ago` (in minutes,
hours, days, or weeks), or else anything GNU `date -d` accepts, as a UTC `DateTime`;
`nothing` if none can.
"""
function parse_datetime(s)
    dt = tryparse(Dates.DateTime, chopsuffix(s, "Z"))
    isnothing(dt) || return dt
    d = tryparse(Dates.Date, s)
    isnothing(d) || return Dates.DateTime(d)
    m = match(r"^(\d+)\s*(minute|hour|day|week)s?\s+ago$"i, s)
    if !isnothing(m)
        unit = Dict("minute" => Dates.Minute, "hour" => Dates.Hour, "day" => Dates.Day, "week" => Dates.Week)[lowercase(m[2])]
        return Dates.now(Dates.UTC) - unit(parse(Int, m[1]))
    end
    out = IOBuffer()
    success(pipeline(ignorestatus(`date -u -d $s +%Y-%m-%dT%H:%M:%S`), stdout=out, stderr=devnull)) || return nothing
    return tryparse(Dates.DateTime, strip(String(take!(out))))
end

# Each fetch is remembered so fleshing out a group whose matches were already considered is free
const fetched = Dict{Tuple{Function,String},Vector{Advisory}}()
fetch_once(fetch, target) = get!(() -> fetch(target), fetched, (fetch, target))

# `f(x)`, but log errors and return no advisories so the other fetches and searches continue
function logging_errors(f, x)
    try
        return f(x)
    catch ex
        @error "Error searching for $x" exception=(ex, catch_backtrace())
        return Advisory[]
    end
end

"""
    considered(haystack; components) -> (; named, advisories, explicit)

The advisories that the haystack's advisory ids name, keyed by id; the advisories that its
other items define; and the packages and projects the items name explicitly (as opposed to
those discovered by grouping the advisories).
"""
function considered(haystack; components)
    named = OrderedDict{String,Vector{Advisory}}()
    advisories = Advisory[]
    explicit = Set{String}()
    consider(fetch, target) = append!(advisories, logging_errors(t -> fetch_once(fetch, t), target))
    function consider_package(pkg)
        consider(SecurityAdvisories.fetch_package_matches, pkg)
        components || return
        foreach(proj -> consider(SecurityAdvisories.fetch_component_matches, proj),
            sort!(collect(SecurityAdvisories.upstream_projects_for_package(pkg))))
    end
    for item in strip.(split(haystack, ','; keepempty=false))
        if is_advisory_id(item)
            @info "fetching $item"
            named[item] = SecurityAdvisories.fetch_combinations([SecurityAdvisories.fetch_advisory(item)])
        elseif is_project_id(item)
            @info "considering the advisories against upstream project $item"
            consider(SecurityAdvisories.fetch_component_matches, item)
            push!(explicit, item)
        elseif is_package_name(item)
            @info "considering the advisories against $item"
            consider_package(item)
            push!(explicit, item)
            components && union!(explicit, SecurityAdvisories.upstream_projects_for_package(item))
        else
            since = parse_datetime(item)
            isnothing(since) && error("unrecognized haystack item $(repr(item)): expected an advisory id, an upstream project id, a package name, or a time")
            # The changes since are what scheduled runs search, so failing to fetch them fails the run
            # (and the next one considers this window again)
            @info "considering the advisories changed since $since and the packages registered since $(since - GENERAL_METADATA_LAG)"
            append!(advisories, SecurityAdvisories.fetch_recent_advisories(; since))
            foreach(consider_package, sort!(SecurityAdvisories.packages_updated_since(since - GENERAL_METADATA_LAG)))
        end
    end
    return (; named, advisories, explicit)
end

# Whether to publish an advisory that was asked for by id: when filtering, any update to an
# existing JLSEC advisory, but a new one only if it's valid and still vulnerable
function publish_named(advisory; filter_results)
    filter_results || return true
    SecurityAdvisories.strip_reviewed!(advisory)
    existing = SecurityAdvisories.find_existing_jlsec(advisory.id, vcat(advisory.upstream, advisory.aliases))
    isnothing(existing) || return true
    keep = SecurityAdvisories.is_valid(advisory) && SecurityAdvisories.is_vulnerable(advisory)
    keep || @warn "$(advisory.id) is not valid or not vulnerable and has no existing JLSEC advisory; skipping it. Re-run with the filter disabled to import it anyway."
    return keep
end

"""
    search(haystack; filter_results, components) -> OrderedDict{String,Vector{Advisory}}

The advisories found per search, keyed by its branch name, per the module docs. The advisories
named by id come first, then component searches, then package searches, so that each takes
precedence over the later ones for the same advisories. Searches with pending pull requests are skipped unless the
haystack named them explicitly. Without `filter_results`, every considered advisory
warrants a search and every match is returned rather than only the relevant ones it owns.
"""
function search(haystack; filter_results, components)
    isempty(strip(haystack)) && error("nothing to search for: give a time, an advisory id, an upstream project id, or a package name")
    (; named, advisories, explicit) = considered(haystack; components)
    results = OrderedDict{String,Vector{Advisory}}(id => filter(adv -> publish_named(adv; filter_results), advs) for (id, advs) in named)
    isempty(advisories) && return results
    @info "considered $(length(advisories)) advisories"
    filter_results && SecurityAdvisories.filter_relevant!(advisories)
    (; packages, projects) = SecurityAdvisories.search_targets(advisories)
    # Skip the discovered searches with pending PRs that jlsec-bot has already opened
    pending = setdiff(SecurityAdvisories.pending_search_branches(), explicit)
    skipped = intersect(union(packages, projects), pending)
    isempty(skipped) || @info "skipping the searches with pending pull requests" skipped
    packages, projects = setdiff(packages, pending), setdiff(projects, pending)
    @info "searching" packages projects
    for (fetch, search_relevant, names) in ((SecurityAdvisories.fetch_component_matches, SecurityAdvisories.search_component, projects),
                                           (SecurityAdvisories.fetch_package_matches, SecurityAdvisories.search_package, packages))
        for name in names
            @info "searching for $name"
            matches = logging_errors(target -> copy(fetch_once(fetch, target)), name)
            results[name] = filter_results ? search_relevant(name, matches) : matches
        end
    end
    return results
end

# The commit message body: how to reproduce a branch's search, and the run that made it
function commit_footer(branch; filter_results)
    footer = "`julia --project=. scripts/search_upstream_advisories.jl \"$branch\" \"$filter_results\" \"false\"`"
    haskey(ENV, "GITHUB_RUN_ID") && (footer *= "\n$(ENV["GITHUB_SERVER_URL"])/$(ENV["GITHUB_REPOSITORY"])/actions/runs/$(ENV["GITHUB_RUN_ID"])")
    return footer
end

# Boolean arguments default to true; only "false" turns them off
function main(haystack = get(ARGS, 1, ""), filter_results = get(ARGS, 2, "") != "false",
              components = get(ARGS, 3, "") != "false", results_path = get(ARGS, 4, "search-results.json"))
    results = search(haystack; filter_results, components)
    branches = SecurityAdvisories.commit_search_branches(results; base = get(ENV, "SEARCH_BASE", "HEAD"), footer = branch -> commit_footer(branch; filter_results))
    SecurityAdvisories.write_search_results(results_path, branches)
end

if abspath(PROGRAM_FILE) == @__FILE__
    main()
end
