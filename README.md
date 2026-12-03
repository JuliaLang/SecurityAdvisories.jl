# The Julia Ecosystem Security Advisory Database

> [!NOTE]
> Security advisories that pertain to artifacts provided by Julia packages (notably JLLs) are published on a best-effort basis and known to be incomplete.

## Overview

There are four key goals of this repository:
* Be the database of security advisories that pertain to packages in the Julia ecosystem.
* Provide the structure for authoring, reviewing, and maintaining these security advisories.
* Export the security advisories in standard format for downstream consumers.
* Provide tooling to search, identify, and import applicable security advisories (*both* upstream and aliasing) from multiple independent advisory databases.

### Scope

This database only supports advisories against packages in the "Julia" ecosystem. The packages in the "Julia" ecosystem are defined to be exactly those in the default [General registry](https://github.com/JuliaRegistries/General).

This is a **security** advisory database; informational and other notices that are not security issues are out of scope.

## Authoring, reviewing, and maintaining JLSEC advisories

New JLSEC advisories are published through a typical pull request process on this repository; see [CONTRIBUTING.md](https://github.com/JuliaLang/SecurityAdvisories.jl/blob/main/CONTRIBUTING.md) for details. The advisory file format is documented in [SCHEMA.md](SCHEMA.md).

Once published, an advisory **shall not** be deleted. If it is determined to have been published in error, its `withdrawn` date should be set.

A particular advisory identifier may be reserved by creating an empty file in `advisories/reserved/` with the reserved ID.

All fields (other than the `id` and `published` timestamp) may be edited through subsequent pull requests; the updated time will be appropriately set after merging.

JLSEC advisories that correspond to advisories in other databases should take care to appropriately set their `alias`, `upstream`, and `related` fields.

## Security advisory export

All advisories in the `advisories/published` folder are automatically exported to JSON files grouped by year in [valid OSV schema](https://ossf.github.io/osv-schema/) on the [`generated/osv` branch](https://github.com/JuliaLang/SecurityAdvisories.jl/tree/generated/osv). Pull request CI does a dry-run of this conversion and validation before merging.

## The tooling

Most of the code in this repository is built to search, convert, and draft advisories that have been published in other databases and pertain either to a Julia package directly (an alias) or pertain to some artifact it redistributes (an upstream).

### Data Sources

* MITRE's CVEs: while these IDs are the unique and canonical identifiers for any major vulnerability, the reports themselves are largely unstructured text and may be of varying quality and may be disputed. They may or may not have structured information about the software **vendor** and **product**, and even versioning information may be missing or lacking. A good example is [CVE-2021-4048](https://www.cve.org/CVERecord?id=CVE-2021-4048).
* NIST's NVD: The National Vulnerability Database takes CVEs and _enriches_ them with additional metadata — most importantly the CPE (Common Platform Enumeration) identifier. The above [CVE-2021-4048 in NVD](https://nvd.nist.gov/vuln/detail/CVE-2021-4048) adds structured identifiers for OpenBLAS (`cpe:2.3:a:openblas_project:openblas:…`) and Julia itself (`cpe:2.3:a:julialang:julia:…`) with very specific version information attached. This enrichment step often lags behind the initial CVE publication by many months.
* ENISA's EUVD: Tracks nearly all CVEs with their own independent identifier (and maybe also advisories from other ecosystems). They _also_ enrich advisories (I think mostly cribbing from CISA's vulnrichment), but do not use CPEs. Instead, they have unstructured vendor, product, and version fields. That version field is _sometimes_ obviously parse-able (e.g., `1.2.0 < 1.2.3`), but often is freetext (`Fixed in libfoo 1.2.3 (Affected 1.2.0,1.2.1,1.2.2)` or `1.0.2 through 1.0.2h` or `All 1.0.2` or ...). Their vendor and product are often populated more rapidly than NVD's CPE. Their summary and details are often qualitatively worse than NVD's.
* GitHub's GHSA: GitHub Security Advisories have their own identifiers and may or may not have a CVE alias. Some GHSAs are "originated" by GitHub, but most are imported from NVD. Note that there are three flavors of GHSAs:
    * There are the advisories available in their advisory database at `github.com/advisories`. *These are not all the GHSAs!*
        * Some GHSAs in this database are GitHub reviewed, tagged with a specific package, package metadata, and an ecosystem. Julia is not (yet!) a reviewed ecosystem. Cf. https://github.com/github/advisory-database/issues/1689.
        * Some GHSAs in this database are not reviewed, but are still accessible at `/advisories` and via API. These are mostly (maybe entirely?) CVEs that were automatically imported from upstream advisory databases (maybe just NVD?).
    * There are advisories published on a repository. These also have `GHSA-xxxx-xxxx-xxxx` ids. You can request GitHub review and GitHub can — as a CVE Numbering Authority — assign and publish a corresponding CVE if appropriate. However, even with that review step, this GHSA will not be available at `/advisories` if not part of a reviewed ecosystem (see above)! They are not available via API unless you specifically ask for the security advisories _at a particular repository_. Without being a part of a reviewed ecosystem, the affected product and version fields are unrestricted plain text. A good example is [GHSA-4g68-4pxg-mw93](https://github.com/JuliaWeb/HTTP.jl/security/advisories/GHSA-4g68-4pxg-mw93), which is on HTTP.jl's repository, names both HTTP and URIs as vulnerable, and has a CVE that was assigned by GitHub staff. The corresponding [CVE-2025-52479](https://nvd.nist.gov/vuln/detail/CVE-2025-52479) has not yet been enriched by the NVD and has no structured information about the packages in the report. It's also worth noting that GitHub's `/advisories` database _did not import_ that CVE from NVD.
* [JuliaRegistries/General](https://github.com/JuliaRegistries/General): The default Pkg registry provides the available package names along with their available versions and upstream repository.
* Every package's source code and dependency graph. All Julia dependencies are tracked in a first-class manner through Pkg and the `Manifest.toml`, but a Julia package might _also_ ship **non-Julia** code. We need to identify these upstream components; they are _not_ tracked in the Manifest. There are four possible ways in which these upstream components might be provided:
    * As a JLL built by BinaryBuilder and a build script in [Yggdrasil](https://github.com/JuliaPackaging/Yggdrasil). These packages are easy to identify (they end in `_jll`!) and are the canonical way to bundle upstream components today. There is ([not yet](https://github.com/JuliaPackaging/BinaryBuilder.jl/issues/639)) structured metadata about these components. JLLs built with BinaryBuilder v0.2.5+ (after June 2020) have a **Sources** section in their README that lists URLs from which sources were downloaded — often including their version numbers. Prior to this, (roughly August 2019-June 2020), this information is best found by correlating against build scripts themselves. A good example is [Cairo_jll@1.18.5+0](https://github.com/JuliaBinaryWrappers/Cairo_jll.jl/tree/Cairo-v1.18.5%2B0). Its README logged that it downloaded and built `cairo-1.18.4.tar.xz` (downloaded from cairographics.org), and it provides that binary as a Julia Artifact pointing to its release (v1.18.5+0) assets. Versions at [Cairo_jll@1.16.0+5](https://github.com/JuliaBinaryWrappers/Cairo_jll.jl/releases/tag/Cairo-v1.16.0%2B5) and prior _do not have this logged_. To identify prior versions, we'd need to correlate against the (likely) Yggdrasil build script.
    * Prior to JLLs, BinaryProvider was briefly used. They used `deps/build.jl` scripts in the higher-level Cairo.jl package to gather artifacts from the `_jll` repositories. Early in BinaryProvider's evolution, they did not list the JLLs in the Project/Manifest, but later they did. See, e.g., [Cairo@0.7.0](https://github.com/JuliaGraphics/Cairo.jl/tree/v0.7.0) and [Cairo@0.8.0](https://github.com/JuliaGraphics/Cairo.jl/tree/v0.8.0).
    * Prior to BinaryProvider, BinDeps was largely used. Here, the `deps/build.jl` went out to all the various package managers (WinRPM, Homebrew, apt-get, yum) to get the built binaries — or it did a wholesale from-source build. See [Cairo@0.6.0](https://github.com/JuliaGraphics/Cairo.jl/tree/v0.6.0), which provided _not just Cairo_, but all its dependencies, too.
    * It is also possible that `deps/build.jl` was (ab)used in other ways, too.
    * It is also possible that `Artifacts.toml` downloads arbitrary executables.
* [GeneralMetadata.jl](https://github.com/JuliaRegistries/GeneralMetadata.jl) exposes the artifact URLs and attempts to reconstruct some metadata about the artifacts if they were built by Yggdrasil. It allows manual editing of upstream information.
* [repology.org](https://repology.org) is a compendium of package metadata across hundreds of software repositories; it helps connect upstream projects to the many names and versions under which they are distributed.

## Automation strategy

There are hundreds of thousands of GitHub advisories and CVEs. The GitHub actions on this repository aim to find new vulnerabilities that have been registered, affect Julia packages, and automatically open pull requests suggesting their inclusion in this database. The biggest challenge is in accurately identifying the relevant package(s) and version(s).

There are four categories of advisory that we need to handle:

* **Advisories first published here**. Advisories can be published here directly via pull request. Subsequent advisories may be created in other databases; these should then later be added as `alias`es.
* **Advisories published on a registered package's GitHub repository**. A GitHub-based package maintainer can create a new GHSA security advisory directly against the canonical (registered) package repository. The versions listed within this GHSA directly correspond to the registered and vulnerable versions, and the JLSEC here **must** have this GHSA listed as one of its `alias`es.
* **Independently-issued advisories**:
    * **discussing or affecting a Julia package**. Any of the advisory databases listed above might publish an advisory with a Julia package mentioned or explicitly listed as `affected`. Thanks to the convention of discussing packages as `Package.jl`, this can be fairly accurately targeted, even within freetext descriptions. The versions here (if there are any) correspond directly against the registered versions of the Package, and the independently-issued advisory **must** be listed as an `alias`.
    * **pertaining to an upstream package that a Julia package bundles**. There are two challenges here; we first must know what upstream projects the Julia packages bundle (and precisely which upstream versions a given Julia package version included), and then even when we know that, we need to be able to conclusively identify _those_ upstream projects in these other advisory databases. The versions listed in this independently-issued advisory are _arbitrary_ and dependent upon the upstream project itself, making range comparisons _fraught_. Because the newly issued JLSEC corresponding to this advisory contains _novel version information_ these advisories **must** be listed as `upstream`.

In addition to the scheduled searches, NVD, EUVD, and GitHub all support fetching all advisories for a specific CPE or repository, respectively. They also support fetching a single CVE or repository at a time.

### Automated searching and drafting of advisories

GitHub Actions enable the automatic search and import of advisories from other databases (GHSA, NVD and EUVD)
and will open pull requests suggesting the inclusion of these new advisories. A search considers a set of advisories
— those that changed after a time, those against an upstream project, or those against a package —
and fleshes each out by the search that owns it: a package search for advisories against a Julia package itself, or
a component search for those against an upstream project (like `repology.org/project/curl`), naming every package
that bundles it, with one pull request per search with findings. Twice a day, a scheduled search considers the
changes since the last run: the changed upstream advisories and the packages registered since then. A search can
also be triggered manually (for now, ask a maintainer to do so) for any comma-separated list of the above, or for an
advisory ID, which is imported by itself in its own pull request.

## References

* [OSV Schema](https://ossf.github.io/osv-schema/)
* [OSV.dev discussions](https://github.com/google/osv.dev/discussions) and issues, in particular:
    * [Best practice for retrospective advisory identifier assignment & dating #3977](https://github.com/google/osv.dev/discussions/3977)
    * [OSV.dev downstream users have a clearly defined user journey to make corrections to OSV records served by OSV.dev with minimal overhead by all parties #2191](https://github.com/google/osv.dev/issues/2191)
* [haskell/security-advisories](https://github.com/haskell/security-advisories)
* [pypa/advisory-db](https://github.com/pypa/advisory-database)
* [rustsec/advisory-db](https://github.com/rustsec/advisory-db)
* [golang/vulndb](https://github.com/golang/vulndb)
* [rubysec/ruby-advisory-db](https://github.com/rubysec/ruby-advisory-db)
* [RConsortium/R-Advisory-Database](https://github.com/RConsortium/R-Advisory-Database)
