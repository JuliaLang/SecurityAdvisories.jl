```toml
schema_version = "1.8.0"
id = "JLSEC-0000-GHSA-w33j-7vcp-p2gj"
modified = 2026-12-23T21:05:21.158Z
aliases = ["GHSA-w33j-7vcp-p2gj"]

[[severity]]
type = "CVSS_V3"
score = "CVSS:3.1/AV:N/AC:L/PR:N/UI:R/S:U/C:H/I:N/A:N"
source = "GHSA"

[[affected]]
pkg = "Pluto"
ranges = ["<= 1.1.1"]

[[jlsec_sources]]
id = "GHSA-w33j-7vcp-p2gj"
imported = 2026-12-23T21:05:20.770Z
modified = 2026-12-22T18:20:32.000Z
published = 2026-12-22T18:20:32.000Z
url = "https://api.github.com/repos/JuliaPluto/Pluto.jl/security-advisories/GHSA-w33j-7vcp-p2gj"
html_url = "https://github.com/JuliaPluto/Pluto.jl/security/advisories/GHSA-w33j-7vcp-p2gj"
```

# On Windows, any website can read `.json` and other files from the computer of a Pluto user

### Summary

On Windows, a website can read files from the computer of a user who has Pluto open, without the `secret`. The website needs to know the full path of the file. In recent versions this works for files that end in `.json`, `.js`, `.png` and similar extensions, which includes files that store login tokens.

Linux is not affected. macOS was not tested, but it handles these paths in the same way as Linux.

### Details

`serve_asset` in `src/webserver/Router.jl` serves the files of the Pluto editor. It turns the URL into a path like this:

```julia
filepath = project_relative_path(frontend_directory(), relpath(HTTP.unescapeuri(uri.path), "/"))
```

On Windows, `relpath("/C:\\x\\y.json", "/")` returns the absolute path `C:\x\y.json`. `joinpath` then drops the frontend folder and returns that absolute path, so Pluto serves the file.

Two other things make this usable from a website:

  - `auth_required` does not ask for the secret when the URL ends in a static file extension.
  - The response has the header `Access-Control-Allow-Origin: *`, so the browser lets any website read the contents.

### Proof of concept

With Pluto 1.1.1 running on Windows with default settings, and an existing file `C:\Users\me\test.json`:

```
curl -i "http://localhost:1234/C%3A%5CUsers%5Cme%5Ctest.json"
```

The response is a 200 with the contents of the file and `Access-Control-Allow-Origin: *`. A website can send the same request with `fetch`. Paths that start with `\\.\C:\` also work.

This was tested by sending HTTP requests directly to Pluto 1.1.1 with Julia 1.13.5 on Windows. It was not tested from a web page in a browser.

### Impact

A website can read files with these extensions if the user running Pluto can read them and the website knows or guesses the path: `.ico`, `.js`, `.css`, `.png`, `.gif`, `.svg`, `.woff2`, `.woff`, `.ttf`, `.eot`, `.otf`, `.json`, `.map`.

Several tools store login tokens in `.json` files in a fixed place in the user's home folder, for example cloud command line tools. The website usually needs the Windows user name to build the path. It also needs the port, which is 1234 by default.

This issue does not let the website change files or run code.

### Affected versions

Confirmed in 1.1.1. From reading the code, the same path handling exists since at least 0.12.4. Versions before 0.19.26 do not check the secret on this route at all, so other file types are probably affected there too.

### Patches

Fixed in 1.1.2: `project_relative_path` rejects every path outside of the requested folder.

### Workarounds

Upgrade to 1.1.2. If you can't upgrade, close Pluto when you are not using it, and do not visit websites that you don't trust while it is open.

### Related

Found while testing the fix for GHSA-p226-m7xj-f8p7. The same patch fixes both issues.

* * *

🤖 Posted for @pankgeorg by an AI agent — harness: Claude Code 2.1.355 · model: claude-opus-5-6
Session: local Claude Code session 67c71fd6-cb26-4be3-8e88-80b1c2fac162

