# Search the upstream databases (GHSA, NVD, and EUVD) for advisories and commit each search's
# findings to its own branch for a pull request apiece. The haystack is a comma-separated list
# of items that each define a set of advisories to consider:
#   * an advisory id, considered by itself
#   * an upstream project id (like `repology.org/project/curl`), whose components' advisories
#     are considered
#   * a package name, whose own advisories are considered — and with `components`, those of
#     every upstream project it bundles
#   * a datetime or a relative time (anything GNU `date -d` accepts, like `3 days ago`), after
#     which the changed upstream advisories are considered, along with those of the packages
#     registered since then (as above)
# The considered advisories are grouped by the search that fleshes each out into a complete
# pull request — a package search for the advisories against a Julia package itself, or a
# component search for those against an upstream project, naming every package that bundles
# it — and each group is searched afresh. The committed branches are described in the JSON
# list written to the `results` path.
using SecurityAdvisories: SecurityAdvisories, Advisory
using GeneralMetadata: GeneralMetadata
using DataStructures: OrderedDict
using Dates: Dates

is_advisory_id(s) = startswith(s, "JLSEC") || startswith(s, "CVE") || startswith(s, "EUVD") || endswith(s, r"GHSA-\w{4}-\w{4}-\w{4}")
is_project_id(s) = haskey(SecurityAdvisories.upstream_projects(), s)
is_package_name(s) = haskey(GeneralMetadata.metadata(), s)
# Anything GNU `date -d` accepts, as a UTC DateTime
parse_datetime(s) = Dates.DateTime(chopsuffix(readchomp(`date -u -d $s +%Y-%m-%dT%H:%M:%S`), "Z"))

# Each fetch is remembered so fleshing out a group whose matches were already considered is free
const fetched = Dict{Tuple{Function,String},Vector{Advisory}}()
fetch_once(fetch, target) = get!(() -> fetch(target), fetched, (fetch, target))

"""
    considered(haystack; components) -> (; advisories, explicit)

The advisories that the haystack's items define, and the packages and projects the items
name explicitly (as opposed to those discovered by grouping the advisories).
"""
function considered(haystack; components)
    advisories = Advisory[]
    explicit = Set{String}()
    packages_since(since) = SecurityAdvisories.packages_updated_since(since)
    function consider_package(pkg)
        append!(advisories, fetch_once(SecurityAdvisories.fetch_package_matches, pkg))
        components || return
        for proj in SecurityAdvisories.upstream_projects_for_package(pkg)
            append!(advisories, fetch_once(SecurityAdvisories.fetch_component_matches, proj))
        end
    end
    for item in strip.(split(haystack, ','; keepempty=false))
        if is_advisory_id(item)
            @info "considering $item"
            append!(advisories, SecurityAdvisories.fetch_combinations([SecurityAdvisories.fetch_advisory(item)]))
        elseif is_project_id(item)
            @info "considering the advisories against upstream project $item"
            append!(advisories, fetch_once(SecurityAdvisories.fetch_component_matches, item))
            push!(explicit, item)
        elseif is_package_name(item)
            @info "considering the advisories against $item"
            consider_package(item)
            push!(explicit, item)
            components && union!(explicit, SecurityAdvisories.upstream_projects_for_package(item))
        else
            since = parse_datetime(item)
            @info "considering the advisories changed and the packages registered since $since"
            append!(advisories, SecurityAdvisories.fetch_recent_advisories(; since))
            foreach(consider_package, packages_since(since))
        end
    end
    return (; advisories, explicit)
end

# `search(target)`, but log errors and return no advisories so the other searches continue
function try_search(search, target)
    try
        return search(target)
    catch ex
        @error "Error searching for $target" ex
        return Advisory[]
    end
end

"""
    search(haystack; filter_results, components) -> OrderedDict{String,Vector{Advisory}}

The advisories found per search, keyed by its branch name, per the module docs. Component
searches come before package searches so their findings take precedence over the same
advisories found by package. Searches with pending pull requests are skipped unless the
haystack named them explicitly. Without `filter_results`, every match is returned rather
than only the relevant ones.
"""
function search(haystack; filter_results, components)
    isempty(strip(haystack)) && error("nothing to search for: give a datetime, an advisory id, an upstream project id, or a package name")
    (; advisories, explicit) = considered(haystack; components)
    (; packages, projects) = SecurityAdvisories.search_targets(advisories)
    # Skip the discovered searches with pending PRs that jlsec-bot has already opened
    pending = setdiff(SecurityAdvisories.pending_search_branches(), explicit)
    packages, projects = setdiff(packages, pending), setdiff(projects, pending)
    @info "searching" packages projects
    relevant = filter_results ? SecurityAdvisories.filter_relevant! : identity
    search_component(proj) = relevant(copy(fetch_once(SecurityAdvisories.fetch_component_matches, proj)))
    search_package(pkg) = relevant(copy(fetch_once(SecurityAdvisories.fetch_package_matches, pkg)))
    results = OrderedDict{String,Vector{Advisory}}()
    for (searcher, names) in ((search_component, projects), (search_package, packages))
        for name in sort!(collect(names))
            @info "searching for $name"
            results[name] = try_search(searcher, name)
        end
    end
    return results
end

# Boolean arguments default to true; only "false" turns them off
function main(haystack = get(ARGS, 1, ""), filter_results = get(ARGS, 2, "") != "false",
              components = get(ARGS, 3, "") != "false", results_path = get(ARGS, 4, "search-results.json"))
    results = search(haystack; filter_results, components)
    branches = SecurityAdvisories.commit_search_branches(results)
    SecurityAdvisories.write_search_results(results_path, branches)
end

if abspath(PROGRAM_FILE) == @__FILE__
    main()
end
