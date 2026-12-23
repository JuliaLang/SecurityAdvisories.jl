module GitHub

using HTTP
using JSON3
using Dates
using DataStructures: OrderedDict as Dict # watch out

using ..SecurityAdvisories: SecurityAdvisories, exists, VersionRange, VersionString, Credit, Reference, Severity, Advisory, AdvisorySource, PREFIX

const GITHUB_API_BASE = "https://api.github.com"

function build_headers(; content_type="application/vnd.github+json")
    headers = [
        "Accept" => content_type,
        "User-Agent" => "Julia-Advisory-Fetcher/1.0",
    ]

    if haskey(ENV, "GITHUB_TOKEN")
        push!(headers, "Authorization" => "Bearer $(ENV["GITHUB_TOKEN"])")
    end

    return headers
end

function create_issue(repo; kwargs...)
    HTTP.post(string(GITHUB_API_BASE, "/repos/", repo, "/issues"), build_headers(),
        sprint(JSON3.write, kwargs))
end

function get_releases(owner, repo)
    response = HTTP.get(string(GITHUB_API_BASE, "/repos/", owner, "/", repo, "/releases"), build_headers())
    if response.status != 200
        error("Failed to fetch advisories: HTTP $(response.status)")
    end

    return JSON3.read(response.body)
end

function parse_link_header(link_header)
    links = Dict{String, String}()

    for link in split(link_header, ",")
        link = strip(link)
        if occursin(";", link)
            url_part, rel_part = split(link, ";", limit=2)
            url = strip(url_part, ['<', '>', ' '])

            rel_match = match(r"rel=\"([^\"]+)\"", rel_part)
            if rel_match !== nothing
                rel = rel_match.captures[1]
                links[rel] = url
            end
        end
    end

    return links
end

function fetch_single_page(url::String, headers::Vector{Pair{String, String}})
    response = HTTP.get(url, headers)

    if response.status != 200
        error("Failed to fetch advisories: HTTP $(response.status)")
    end

    advisories = JSON3.read(response.body)

    # Parse link header for pagination
    next_url = nothing
    link_header = ""

    # Find Link header (case-insensitive)
    for (key, value) in response.headers
        if lowercase(key) == "link"
            link_header = value
            break
        end
    end

    if !isempty(link_header)
        links = parse_link_header(link_header)
        next_url = get(links, "next", nothing)
    end

    return advisories, next_url
end

function fetch_all_pages(base_url::String, headers::Vector{Pair{String, String}})
    all_advisories = []
    current_url = base_url
    page = 1

    @info "GHSA: gathering all results from $base_url"
    while current_url !== nothing
        advisories, next_url = fetch_single_page(current_url, headers)
        append!(all_advisories, advisories)

        current_url = next_url
        page += 1
    end

    return all_advisories
end

function fetch_advisories(since::Dates.DateTime)
    since_str = Dates.format(since, "yyyy-mm-ddTHH:MM:SS") * "Z"

    base_url = "$GITHUB_API_BASE/advisories"
    headers = build_headers()

    params = [
        "modified" => ">=$since_str",
        "per_page" => "100"
    ]

    # Build URL with query parameters
    query_string = join(["$(k)=$(HTTP.escapeuri(v))" for (k, v) in params], "&")
    full_url = "$base_url?$query_string"

    all_advisories = fetch_all_pages(full_url, headers)

    return all_advisories
end

function fetch_file(owner, repo, path; ref=nothing)
    headers = build_headers(content_type = "application/vnd.github.raw+json")
    url = string(GITHUB_API_BASE, "/repos/", owner, "/", repo, "/contents/", path)
    if ref !== nothing
        url *= "?ref=$ref"
    end
    response = HTTP.get(url, headers)
    if response.status != 200
        error("Failed to fetch $owner/$repo/$path: HTTP $(response.status)")
    end

    return String(response.body)
end

"""
    fetch_ghsa(ghsa)

Fetch a single GitHub advisory. When passed a GHSA id directly, this only searches the canonical advisory database.
There may be other advisories that are only published on a repository and only available that way. Those may be
specified by either the Web URL, API URL, or simply with org/repo/GHSA. For example:

* GHSA-4g68-4pxg-mw93 (but this one would not be found in the database until Julia is blessed)
* https://github.com/JuliaWeb/HTTP.jl/security/advisories/GHSA-4g68-4pxg-mw93
* https://api.github.com/repos/JuliaWeb/HTTP.jl/security-advisories/GHSA-4g68-4pxg-mw93
* JuliaWeb/HTTP.jl/GHSA-4g68-4pxg-mw93
"""
function fetch_ghsa(ghsa)
    startswith(ghsa, "GHSA") && return fetch_database_ghsa(ghsa)
    m = match(r"([^/]+)/([^/]+)/(?:security[/-]advisories/)?(GHSA-\w{4}-\w{4}-\w{4})$", ghsa)
    isnothing(m) && throw(ArgumentError("unknown GHSA identifier $ghsa"))
    owner, repo, id = m.captures
    return fetch_repo_ghsa(owner, repo, id)
end

function vuln_id(vuln, input=nothing)
    (isnothing(input) || startswith(input, "GHSA")) && return vuln.ghsa_id
    m = match(r"([^/]+)/([^/]+)/(?:security[/-]advisories/)?(GHSA-\w{4}-\w{4}-\w{4})$", input)
    owner, repo, id = m.captures
    return "$owner/$repo/$id"
end

function fetch_repo_ghsa(org, repo, ghsa)
    url = "$GITHUB_API_BASE/repos/$org/$repo/security-advisories/$ghsa"
    return fetch_single_page(url, build_headers())[1]
end

function fetch_database_ghsa(ghsa)
    base_url = "$GITHUB_API_BASE/advisories"
    headers = build_headers()

    params = [
        "ghsa_id" => ghsa,
        "per_page" => "100"
    ]

    # Build URL with query parameters
    query_string = join(["$(k)=$(HTTP.escapeuri(v))" for (k, v) in params], "&")
    full_url = "$base_url?$query_string"

    all_advisories = fetch_all_pages(full_url, headers)

    return only(all_advisories)
end

function fetch_repo_advisories(owner, repo)
    base_url = "$GITHUB_API_BASE/repos/$owner/$repo/security-advisories"
    headers = build_headers()

    params = [
        "per_page" => "100"
    ]

    # Build URL with query parameters
    query_string = join(["$(k)=$(HTTP.escapeuri(v))" for (k, v) in params], "&")
    full_url = "$base_url?$query_string"


    all_advisories = fetch_all_pages(full_url, headers)

    return all_advisories
end

function fetch_package_advisories(pkg)
    # First look up the pkg's GitHub repository from the registry
    repos = SecurityAdvisories.registry_repositories()
    uuids = SecurityAdvisories.uuids_from_name(pkg)
    length(uuids) == 1 || error("Package $pkg has $(length(uuids)) entries in the registry; it may need an update")
    uuid = only(uuids)
    repo = get(repos, uuid, nothing)
    isnothing(repo) && error("No repository found for package $pkg with UUID $uuid")
    m = match(r"^https://github.com/([^/]+)/([^/]+)$", repo)
    isnothing(m) && return []
    owner, repo_name = m.captures
    return fetch_repo_advisories(owner, chopsuffix(repo_name, ".git"))
end

function fetch_branches(owner, repo)
    url = "$GITHUB_API_BASE/repos/$owner/$repo/branches?per_page=100"
    vec = fetch_all_pages(url, build_headers())
    return [b["name"] for b in vec]
end

# The GitHub repositories of the registered packages, as lowercase "owner/repo"s
const PACKAGE_REPOSITORIES = Ref{Set{String}}()
function is_package_repository(owner_repo)
    if !isassigned(PACKAGE_REPOSITORIES)
        matches = match.(r"^https://github\.com/([^/]+/[^/]+?)(?:\.git)?/?$"i, values(SecurityAdvisories.registry_repositories()))
        PACKAGE_REPOSITORIES[] = Set(lowercase(m[1]) for m in matches if !isnothing(m))
    end
    return lowercase(owner_repo) in PACKAGE_REPOSITORIES[]
end

"""
    package_ecosystem(advisory, package)

The ecosystem of one of the `advisory`'s affected `package`s. The ecosystem of a repository's own
advisory is often left blank or as "other", as GitHub doesn't support Julia's. It's "julia" if the
advisory is on a registered package's repository and names a registered package — which might not
be the repository's own.
"""
function package_ecosystem(advisory, package)
    ecosystem = something(get(package, :ecosystem, nothing), "")
    strip(lowercase(ecosystem)) in ("", "other") || return ecosystem
    m = match(r"^https://api\.github\.com/repos/([^/]+/[^/]+)/security-advisories/", something(get(advisory, :url, nothing), ""))
    isnothing(m) && return ecosystem
    SecurityAdvisories.registry_has_package(chopsuffix(package[:name], ".jl")) || return ecosystem
    return is_package_repository(m[1]) ? "julia" : ecosystem
end

function vendor_product_versions(advisory)
    vpv = Tuple{String,String,String}[]
    for v in get(advisory, :vulnerabilities, [])
        exists(v, :package) || continue
        exists(v[:package], :name) || continue
        (exists(v, :vulnerable_version_range) || exists(v, :first_patched_version)) || continue

        # Use Semantic Version numbers if we are in a Julia ecosystem
        ecosystem = package_ecosystem(advisory, v[:package])
        T = strip(lowercase(ecosystem)) == "julia" ? VersionNumber : VersionString
        # Start with the vulnerable version range (or all versions if it doesn't exist)
        r = something(tryparse(VersionRange{T}, get(v, :vulnerable_version_range, "")), VersionRange{T}("*"))
        # And then if there's patched versions, amend the upper bound to exclude it
        if exists(v, :first_patched_version)
            r = VersionRange{T}(r.lb, T(v[:first_patched_version]), r.lbinclusive, false)
        end
        push!(vpv, (ecosystem, v[:package][:name], isnothing(r) ? vulnerable_version_range : string(r)))
    end
    return vpv
end

affected_julia_packages(advisory) = SecurityAdvisories.affected_julia_packages(get(advisory, :description, ""), vendor_product_versions(advisory))

function advisory(vuln)
    (; affected, upstreams) = affected_julia_packages(vuln)

    # Aliases are in multiple places:
    aliases = String[vuln.ghsa_id]
    exists(vuln, :cve_id) && push!(aliases, vuln.cve_id)
    exists(vuln, :identifiers) && append!(aliases, getproperty.(vuln.identifiers, :value))
    unique!(aliases)

    # GitHub stores severities all over the place
    severities = Severity[]
    if exists(vuln, :cvss_severities, :cvss_v3, :vector_string)
        push!(severities, Severity("CVSS_V3", vuln.cvss_severities.cvss_v3.vector_string, "GHSA"))
    end
    if exists(vuln, :cvss_severities, :cvss_v4, :vector_string)
        push!(severities, Severity("CVSS_V4", vuln.cvss_severities.cvss_v4.vector_string, "GHSA"))
    end
    if exists(vuln, :cvss, :vector_string)
        push!(severities, Severity(vuln.cvss.vector_string; source = "GHSA"))
    end
    unique!(x->x.type, severities)

    # Credits are also messy
    credits = Credit[]
    for c in something(get(vuln, :credits, nothing), [])
        name = something(get(c, :login, nothing), get(get(c, :user, Dict()), :login, nothing), missing)
        ismissing(name) && continue
        contact = get(get(c, :user, Dict()), :html_url, nothing)
        type = get(c, :type)
        push!(credits, Credit(name, contact === nothing ? String[] : [contact], type))
    end

    return Advisory(;
        id = string(PREFIX, "-0000-", vuln.ghsa_id),
        withdrawn = exists(vuln, :withdrawn_at) ? Dates.now(Dates.UTC) : nothing,
        (isempty(upstreams) ? :aliases : :upstream) => aliases,
        # related -- nothing structured
        summary = get(vuln, :summary, nothing),
        details = get(vuln, :description, nothing),
        severity = severities,
        affected = affected,
        references = [Reference(url=ref) for ref in something(get(vuln, :references, nothing), [])],
        credits = credits,
        jlsec_sources = [AdvisorySource(;
            id = vuln.ghsa_id,
            modified = Dates.DateTime(chopsuffix(vuln.updated_at, "Z")),
            published = Dates.DateTime(chopsuffix(vuln.published_at, "Z")),
            imported = Dates.now(Dates.UTC),
            url = vuln.url,
            html_url = vuln.html_url,
            affected = upstreams,
            )]
        )
end


end