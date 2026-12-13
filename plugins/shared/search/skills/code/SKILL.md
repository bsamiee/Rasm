---
name: code
description: "Use to find dependency declarations, SDK interfaces, upstream examples, release changes, or code across repositories"
---

# [SEARCH_CODE]

Start with the consumer's resolved dependency and build target. Read declarations in its installed artifact, SDK, or matching source revision. Find usage in upstream tests and examples before searching other repositories.

## [01]-[RESOLUTION]

Run the dependency query from the consuming project, then inspect the artifact it selects.

```bash
dotnet nuget why '<project-file>' '<package>' --framework '<framework>'
pnpm why '<package>'
uv tree --frozen --invert --package '<package>'
cargo tree --locked --invert '<crate>@<version>'
swift package --disable-automatic-resolution show-dependencies --format json
```

- .NET uses compile and runtime assets for each target in `project.assets.json`. `dotnet nuget locals global-packages --list` locates the cache
- TypeScript resolves from the consuming package with its `exports` conditions. Follow its `node_modules` link to the installed version
- Python reads from the project's interpreter and its installed stubs. Distribution and import names can differ
- Rust uses `cargo metadata --locked` to locate a crate's `manifest_path`. `cargo tree -e features` shows enabled features
- C and C++ take headers, macros, and target flags from the consumer's `compile_commands.json` entry

## [02]-[DECLARATIONS]

Open the complete signature, overloads, and adjacent documentation. Pass `--no-ignore` to `rg` when searching ignored installed files.

```bash
rg -nF -- '.<member>' '<assembly-doc>.xml'
ilspycmd -l cisde '<assembly>' | rg -nF -- '<type>'
ilspycmd -m '<xml-doc-id>' '<assembly>'
ilspycmd -t '<qualified-type>' '<assembly>'
ilspycmd -p -o '<dir>/decompiled' '<assembly>'
uv run --no-sync python -m pydoc '<module>.<member>'
uv run --no-sync python -m inspect '<module>:<qualified-member>'
xcrun swift-synthesize-interface -module-name '<module>' -sdk "${ xcrun --sdk '<sdk>' --show-sdk-path;}" \
    -target '<target-triple>' -include-submodules
fd -e swiftinterface . "${ xcrun --sdk '<sdk>' --show-sdk-path;}/System/Library/Frameworks/<module>.framework"
javap -classpath '<classpath>' '<qualified-class>'
```

- .NET XML documentation names members by ID. Read the runtime assembly for method bodies and the compile asset for the exposed API
- Preserve type arity in ILSpy names and method arity in XML IDs
- MSBuild `-getProperty:MSBuildToolsPath` locates SDK targets. Inspect package `build` and `buildTransitive` imports in the restored graph
- Swift overlays can appear only in the SDK's target-specific `.swiftinterface`. Find it within the framework and read it alongside synthesis
- Python overloads can live in `.pyi` files or a separate stub distribution. Use `inspect -d` for module origin and cache paths
- Rust library and compiler sources sit under `lib/rustlib/src/rust/library` and `lib/rustlib/rustc-src/rust/compiler` in the active sysroot
- Nix `nh search options --scope=<scope> --json '<option>'` finds option declarations. Evaluate the locked configuration for effective values
- CLI subcommand help defines accepted flags. Query the completer with `carapace '<tool>' export` and read matching `Name` and `LocalFlags`

Read uninstalled releases from their registry artifacts. Use `dotnet package download` for the `.nupkg` and an isolated interpreter for Python.

```bash
dotnet package download '<package>@<version>' --output '<dir>'
unzip -p '<archive>.nupkg' 'lib/<framework>/*.xml' | rg -nF -- '.<member>'
uv run --no-project --isolated --with '<distribution>==<version>' python -m pydoc '<module>.<member>'
```

Read Nix library documentation and source from the input named in the consumer's lock.

```bash
printf '%s\n' ':doc lib.<member>' \
    | nix repl --impure --expr '{ lib = (builtins.getFlake "<flake-dir>").inputs.<input>.lib; }'
rg -n -B 12 -- '<term>' "${ nix eval --raw --impure --expr '(builtins.getFlake "<flake-dir>").inputs.<input>.outPath';}/lib"
```

For a TypeScript export inventory, pass the consuming directory with its `package.json` and an import specifier. A package name includes resolvable subpaths. A subpath limits the inventory to that entry.

```bash
npm ci --prefix '<skill-dir>/scripts'
node '<skill-dir>/scripts/exports.ts' '<project-dir>' '<specifier>'
```

Run `npm ci` once per skill installation. The script prints a folder of TSVs with export names, declaration spans, and doc summaries. Read the resolved declaration at its reported span.

Inspect a configuration schema directly. For an uninstalled package, install the requested release into a scratch directory with its own `package.json` and pass that directory to the inventory.

```bash
jq --arg name '<definition>' '(."$defs" // .definitions)[$name]' '<schema-file>'
npm --prefix '<scratch-project>' install --no-save --ignore-scripts '<package>@<version>'
```

## [03]-[EXAMPLES]

Ask one question using the actual symbol name. Resolve an unfamiliar library ID with `ctx7 library`. `ctx7 docs --tag` can return the closest indexed release. Use `ctx7 code --tag` with a Git tag or commit for source.

```bash
ctx7 library '<package>' '<question>'
ctx7 search '<question>' --library '<first-library>' --library '<second-library>' --language '<language>'
ctx7 docs '<library-id>' '<question>' --tag '<package-version>'
ctx7 code '<library-id>' '<member>' --op definition --tag '<tag-or-commit>'
ctx7 code '<library-id>' '<literal>' -F -g '<glob>' -C 3 --tag '<tag-or-commit>'
ctx7 code '<library-id>' --op read --path '<path>#L<start>-L<end>' --tag '<tag-or-commit>'
```

- Use `--op references` for callers, `outline` for declarations in a file, and `list` for paths. Follow the `Next:` line for pagination
- Use a repository ID for `ctx7 code`. Documentation-only `/websites/` and `/llmstxt/` IDs lack source
- Use `ctx7 library --json` to compare candidates by indexed versions, source availability, and benchmark score
- If Context7 reports indexing in progress and exits 75, retry after its stated wait
- Search installed package READMEs and guidance with `rg -nF --no-ignore -g '*.md' -- '<term>' '<package-dir>'`

Use DeepWiki to find relevant code paths in a public repository. Replace the method with `read_wiki_contents` for full pages and their source ranges. Ask about specific symbols with `ask_wiki_question` and a `question` argument. The question method accepts up to ten repository names as an array. Open cited files at the consumer's revision before relying on generated answers from either service.

```bash
xh -I -b POST https://mcp.deepwiki.com/mcp 'Accept:application/json, text/event-stream' jsonrpc=2.0 id:=1 method=tools/call \
    'params[name]=read_wiki_structure' 'params[arguments][repoName]=<owner>/<repo>' \
    | rg -r '$1' '^data: (.*)' | jq -r '.result.content[].text'
```

Use Sourcegraph to combine terms or search by regular expression across indexed repositories. Add `fork:yes` or `archived:yes` to include either class. Use Grep for literal code fragments or set `useRegexp` for a pattern. Open the complete matched example to read its setup and types.

```bash
xh -I -b 'https://sourcegraph.com/.api/search/stream' 'Accept:text/event-stream' v==V3 \
    q=='<term> AND <term> lang:<language> count:<n>' | rg -r '$1' '^data: (\[.*)' \
    | jq -c '.[] | select(.type == "content") | {repository, commit, path, matches: .lineMatches}'
xh -I -b POST https://mcp.grep.app 'Accept:application/json, text/event-stream' jsonrpc=2.0 id:=1 method=tools/call \
    'params[name]=searchGitHub' 'params[arguments][query]=<code-fragment>' 'params[arguments][language][]=<language>' \
    | rg -r '$1' '^data: (.*)' | jq -r '.result.content[].text'
```

Sourcegraph reports zero-based `lineNumber` values. Inspect its final `progress` event for partial coverage.

## [04]-[REPOSITORIES]

Find the repository, package directory, and commit in release metadata. If metadata lacks a commit, list remote tags for the version's exact spelling.

```bash
rg -n '<(repository|projectUrl)\b' '<package-manifest>.nuspec'
pnpm view '<package>@<version>' repository.url repository.directory gitHead --json
xh -I -b 'https://pypi.org/pypi/<distribution>/<version>/json' | jq '.info.project_urls'
cargo info '<crate>@<version>' | rg '^repository:'
jq '{commit: .git.sha1, path_in_vcs}' '<crate-dir>/.cargo_vcs_info.json'
git ls-remote --tags '<repository-url>'
```

`gh search code` searches indexed default branches. For a specific tag or commit, read the directory or file with `ref` or search a local checkout.

```bash
gh search code '"<literal>" path:<path>' --repo '<owner>/<repo>' --json path,textMatches
gh api -X GET 'repos/<owner>/<repo>/contents/<path>' -f 'ref=<tag-or-commit>' -H 'Accept: application/vnd.github.raw+json' \
    | rg -nF -C3 -- '<literal>'
git grep -nF -e '<literal>' '<tag-or-commit>' -- '<path>'
```

- GitHub MCP `get_repository_tree` accepts `tree_sha` and `path_filter` for paths at a revision
- GitHub MCP `get_file_contents` accepts `ref` or `sha` for complete files and `fields` for directory entries
- GitHub MCP `get_file_blame` accepts `ref`, `start_line`, and `end_line` for commit attribution by line range

GitHub wikis use separate Git repositories. List pages from a wiki checkout or its page index, then read a URL-encoded page name as Markdown.

```bash
git -C '<wiki-checkout>' ls-tree -r --name-only HEAD
xh -I -b 'https://raw.githubusercontent.com/wiki/<owner>/<repo>/<encoded-page>.md' | rg -nF -C 3 -- '<term>'
```

## [05]-[RELEASES]

Use the configured registry for available versions and upstream release notes for behavior changes.

```bash
dotnet package search '<package>' --exact-match --prerelease --format json
pnpm view '<package>' dist-tags versions time --json
uv tree --frozen --outdated --package '<package>'
xh -I -b 'https://pypi.org/pypi/<distribution>/<version>/json' \
    | jq '{description: .info.description, requires: .info.requires_dist, uploads: [.urls[].upload_time_iso_8601]}'
cargo info '<crate>'
nh search packages --json '<package>'
xh -I -b 'https://search.devbox.sh/v2/pkg' name=='<package>' \
    | jq -r --arg system '<system>' '.releases[] | [.version, .last_updated, (.platforms[] | select(.system == $system) | .commit_hash)] | @tsv'
gh release view '<tag>' --repo '<owner>/<repo>' --json body --jq .body
ctx7 get-upgrade-guide '<library-id>' '<from-version>' '<to-version>' --page '<page>'
```

- NuGet registration metadata records `published` for a release. Use the registration resource advertised by the configured source
- Read a tagged changelog when the tag has no release entry
- Context7 upgrades use exact release endpoints and return a page at a time for long guides
- GitHub MCP `check_dependency_vulnerabilities` looks up advisories and patched releases for packages by ecosystem, name, and version

## [06]-[SURVEYS]

Use `gh search repos` for discovery. Batch known repositories with GraphQL aliases. Use a GitHub App installation token for reads within its permissions and check the limits GitHub reports for that token.

```bash
survey_token=${ gh-token generate --app-id "${GITHUB_APP_ID}" --installation-id "${GITHUB_APP_INSTALLATION_ID}" \
    --key <(printf '%s' "${GITHUB_APP_PRIVATE_KEY}") --token-only;}
GH_TOKEN=${survey_token} gh api rate_limit --jq '.resources | map_values({remaining, reset})'
jq -Rrn '[inputs | select(length > 0) | split("/") as [$owner, $repo]
    | "r\(input_line_number): repository(owner: \($owner | tojson), name: \($repo | tojson)) { ...R }"]
    | "query { \(join(" ")) } fragment R on Repository { nameWithOwner stargazerCount pushedAt isArchived licenseInfo { spdxId } latestRelease { tagName publishedAt } }"' '<repository-list>' \
    | GH_TOKEN=${survey_token} gh api graphql -F query=@- --jq '.data[] | values'
unset survey_token
```

Put one `owner/repo` per line in `<repository-list>`. Reduce batch size if GitHub reports a query resource limit.
