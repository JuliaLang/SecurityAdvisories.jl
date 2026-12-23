```toml
schema_version = "1.8.0"
id = "JLSEC-0000-GHSA-p226-m7xj-f8p7"
modified = 2026-12-23T21:05:21.486Z
aliases = ["GHSA-p226-m7xj-f8p7"]

[[severity]]
type = "CVSS_V3"
score = "CVSS:3.1/AV:N/AC:L/PR:N/UI:R/S:U/C:H/I:H/A:H"
source = "GHSA"

[[affected]]
pkg = "Pluto"
ranges = [">= 0.19.26, <= 1.1.1"]

[[credits]]
name = "fizzbeom"
type = "REPORTER"

[[jlsec_sources]]
id = "GHSA-p226-m7xj-f8p7"
imported = 2026-12-23T21:05:21.486Z
modified = 2026-12-22T18:20:31.000Z
published = 2026-12-22T18:20:31.000Z
url = "https://api.github.com/repos/JuliaPluto/Pluto.jl/security-advisories/GHSA-p226-m7xj-f8p7"
html_url = "https://github.com/JuliaPluto/Pluto.jl/security/advisories/GHSA-p226-m7xj-f8p7"
```

# Any website can run code on the computer of a Pluto user: `/sample/` skips the secret and accepts `..`

### Summary

A website can run Julia code on the computer of a user who has Pluto open with default settings. The user only has to open the web page. The website does not need the `secret`.

Two problems in the `/sample/` route make this possible:

 1. A path that ends in `.json`, `.js`, `.png` or a similar extension does not need the secret.
 2. The file name after `/sample/` can contain `..`, so it can point to any file.

### Details

`auth_required` in `src/webserver/Authentication.jl` treats every path with a static file extension as public. It does not check that the path belongs to a static file.

`serve_sample` in `src/webserver/Router.jl` takes the file name from the decoded path and joins it to the `sample` folder:

```julia
sample_filename = split(HTTP.unescapeuri(uri.path), "sample/")[2]
sample_path = project_relative_path("sample", sample_filename)
```

There is no check for `..`. Then `SessionActions.open` copies the file as a sample and runs it. `execution_allowed` is `true` by default, so there is no Safe preview.

The slashes are written as `%2F`, so the router still sees one path segment after `/sample/`.

The website needs a notebook file that Pluto can read. It can put one in `Downloads` with an automatic download. The last step is a normal page navigation. It needs no cookie, so `SameSite=Strict` does not help.

On Windows, a network path such as `/sample/%5C%5Chost%5Cshare%5Cx.json` may work without a download, because `joinpath` then returns `\\host\share\x.json`. I checked only the path code for this, not a real Windows system.

From reading the code, the first affected release is 0.19.26. I tested only 1.1.1.

### Proof of concept

I tested Pluto 1.1.1 with Julia 1.10.14 on Linux and Chrome 159.

 1. Start Pluto with default settings: `import Pluto; Pluto.run()`

 2. Without the secret, this normal request gives 403, as expected:

```
curl -i "http://localhost:1234/sample/Basic.jl"
```

This request gives 302 and opens and runs `Basic.jl`:

```
curl -i "http://localhost:1234/sample/Basic.jlsample%2Fx.json"
```

The same route also accepts `..` in the file name, so it can run a notebook file that a website has downloaded to the user's computer. The reporter confirmed this with a web page. We have left that page out, to give users time to upgrade.

### Impact

If a user has Pluto open and opens a bad website, the website can run any code with the rights of the user. It can read and change files and steal passwords and keys.

The website must know the port. The default is 1234, and Pluto uses another port if 1234 is busy. The attack also needs the default Julia and `Downloads` folders. If the browser asks before it saves a file, the user must also accept the download.

### Patches

Fixed in 1.1.2: `/sample/` always needs the secret, and Pluto rejects paths outside of the `sample` folder.

### Workarounds

Upgrade to 1.1.2. If you can't upgrade, close Pluto when you are not using it, and do not visit websites that you don't trust while it is open.

### Related

The same patch fixes GHSA-w33j-7vcp-p2gj.

I (the reporter) reviewed this report and the PoC myself before submitting.

