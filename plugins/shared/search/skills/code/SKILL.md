---
name: code
description: "Use when a task needs facts about a dependency, SDK, or repository, covering versioned signatures, usage, source at a tag, releases, and surveys of public code"
argument-hint: "[question, package, or repository]"
---

# [SEARCH_CODE]

Open every library question with `scripts/library.sh`, settle each signature on installed files, and take a later section for what stays open. Commands run from this skill's folder unless a comment names another, and `<dir>` is a folder git ignores.

[SCRIPTS]:
- [01]-[LIBRARY](scripts/library.sh): Cited answer, signatures, call sites, documentation, issues, and release notes of one library at one version
- [02]-[GITHUB](scripts/github.sh): `gh` under a GitHub App's token, for every read of public repositories
- [03]-[EXPORTS](scripts/exports.ts): Every export of a TypeScript package with its declaration span

Rules for every step:
- Version: a fact holds for one version, so each read names the tag or version its project resolves
- Branch: default branches run ahead of releases, and a signature read there can differ from the one a project compiles against
- Installed: package files on disk decide over a tag, as a local patch, a build target, or a generator changes what a project sees
- Generated: answers and documentation summaries are model text, and code they quote is settled by the file its `[n]` or `Source:` names
- Quota: tokens of one GitHub account share a pool that parallel agents drain to HTTP 403, so `scripts/github.sh` reads and `gh` writes
- Stdin: `xh` takes `-I` on every call, as it sends piped or redirected stdin as a body and turns a GET into a POST
- Ignored: `rg` takes `--no-ignore` under `node_modules`, `.venv`, and other ignored folders, which read as empty without it
- Use `search:web` for questions no package or repository answers

## [01]-[LIBRARY]

1. Read the version its project resolves, from that project's folder:

```bash
dotnet nuget why '<project-file>' '<package>'
pnpm why '<package>' --depth 1
uv tree --frozen --invert --package '<package>' --depth 1
cargo tree --locked --invert '<crate>' --depth 1
swift package --disable-automatic-resolution show-dependencies --format json | jq -r '.. | objects | select(.identity? == "<package>") | .version' | sort -u
```

2. Ask one question with each member it concerns:

```bash
scripts/library.sh '<question naming the members>' 'pkg:<type>/<name>@<version>' '<member>' '<member>'
scripts/library.sh '<question naming the members>' '<owner>/<repo>@<version>' '<member>'
```

- Package: type is `nuget`, `npm`, `pypi`, `cargo`, `golang`, or `maven`, and its registry entry leads to the repository and tag
- Repository: libraries outside a registry, and tools, take `<owner>/<repo>`
- Version: left out, a package reads at its stable release and a repository at its default branch
- Member: written as a call site writes it (`Schedule.exponential(`), as call sites match that text and its qualified name finds the definition

3. Read the digest, its parts in order:
    - Heading: tag read, publish date, stable and latest releases, and advisories against this version
    - `Answer`: cited text for this version, `[n]` naming files, issues, and pages of its repository and documentation site
    - `<member> at <tag>`: each `definition` as signature with file and line span, then each `call site` from tests and examples at the tag
    - `Public code holding <member>`: one call site per repository, most relevant first
    - `Documentation`: passages under a `Library:` line naming the release served, current where a tag carries a package prefix
    - `Issues and pull requests`, `Release notes`: reports and changes naming a member
    - Absent part: nothing found, as an empty part prints no heading
4. Open source behind a signature, its callers, or an error message at the tag:

```bash
ctx7 code '/<owner>/<repo>' --op read --path '<path>#L<start>-L<end>' --tag '<tag>'
ctx7 code '/<owner>/<repo>' '<member>' --op references --tag '<tag>'
ctx7 code '/<owner>/<repo>' '<literal>' -F -C 3 -g '<glob>' --tag '<tag>'
```

5. Settle each signature a change compiles against on installed files, and ask again in names the digest taught for what stays open

Registry errors of 404 mean no such name or version is published. `ctx7` exits 75 while it indexes a tag, and the same command answers after the wait it prints. `ctx7` counts source reads per minute across parallel agents, and a member part reading `Too many source code requests` answers after that minute.

## [02]-[INSTALLED]

Files a project builds against, read from its folder:

```bash
# .NET: overloads of a member as documentation IDs, then a type's source with comments
packages=${ dotnet nuget locals global-packages --list | rg -o '/.*';}
rg -oIN 'M:[\w.`]+\.<Member>(``\d+)?\([^"]*' "${packages}/<id>/<version>/lib/<framework>" -g '*.xml'
ilspycmd -l cisde '<assembly>.dll' | rg '<Type>'
ilspycmd -t '<Namespace.Type`N>' '<assembly>.dll' | rg -nU '(^[ \t]*///.*\n)*([ \t]*\[.*\]\n)*[ \t]*public .*\b<Member>(<[^>]*>)?\(.*'

# MSBuild: target with its condition and inputs, SDK folders being links under some installs
rg -n --follow -A3 '<Target Name="<target>"' "${ dotnet msbuild '<project-file>' -getProperty:MSBuildToolsPath;}"

# TypeScript: exports as TSV files with name, kind, span, and summary
node '<skill-dir>/scripts/exports.ts' '<project-dir>' '<specifier>'

# Python: source of a member, then typed overloads from stubs
uv run --frozen python -m inspect '<module>:<member>'
rg -nU --no-ignore 'def <member>\([^)]*\)[^:]*:' "${ uv run --frozen python -c 'import sysconfig; print(sysconfig.get_path("purelib"))';}"/<package>* -g '*.pyi'

# Rust: public declaration in the resolved crate, then in the standard library
rg -n -A8 '^\s*pub (\w+ )*(fn|struct|enum|trait|type|const|static|macro) <Symbol>\b' -g '*.rs' \
    "${ cargo metadata --locked --format-version 1 | jq -r '.packages[] | select(.name == "<crate>") | .manifest_path | rtrimstr("/Cargo.toml")';}"
rg -n -A8 '^\s*pub (\w+ )*(fn|struct|enum|trait|type) <Symbol>\b' "${ rustc --print sysroot;}/lib/rustlib/src/rust/library" -g '*.rs'

# Swift: interface of an SDK module, then overlays that synthesis leaves out
xcrun swift-synthesize-interface -module-name '<Module>' -sdk "${ xcrun --show-sdk-path;}" \
    -target "arm64-apple-macos${ xcrun --show-sdk-version;}" -include-submodules | rg -n '<Member>'
fd -e swiftinterface arm64e-apple-macos "${ xcrun --show-sdk-path;}/System/Library/Frameworks/<Module>.framework" -X rg -n '<Member>'

# Java: members of classes on a classpath
javap -classpath '<jar>:<jar>' '<package.Class>' '<package.Class>'

# Nix: option type, default, and declaring file
nh search options --scope=<nixpkgs|home-manager|nix-darwin> --json '<option>' | jq -c '.results[] | {option_name, option_type, option_default, option_source}'

# Command line tools: flags of a subcommand
carapace '<tool>' export | jq -c '.. | objects | select(.Name? == "<subcommand>") | {Short, LocalFlags}'
```

- .NET XML IDs carry method arity as ``` ``N ``` and type arity as `` `N ``, and XML of a lower framework can list members its assembly lacks
- `exports.ts` takes `npm ci --prefix '<skill-dir>/scripts'` once per installed copy of this skill, and reads a subpath (`effect/Schedule`) alone
- C and C++ headers, macros, and flags come from a file's entry in `compile_commands.json`

Releases a project has yet to install, read from their registry archive:

```bash
dotnet package download '<package>@<version>' --output '<dir>'
mkdir -p '<dir>/<package>' && curl -fsSL "${ pnpm view '<package>@<version>' dist.tarball;}" | tar -xz --strip-components 1 -C '<dir>/<package>'
mkdir -p '<dir>/<crate>' && curl -fsSL 'https://static.crates.io/crates/<crate>/<crate>-<version>.crate' | tar -xz --strip-components 1 -C '<dir>/<crate>'
uv run --no-project --isolated --with '<package>==<version>' python -m inspect '<module>:<member>'
```

## [03]-[SOURCE]

Repository reads at a tag, branch, or commit (`<ref>`):

```bash
# Paths with sizes
scripts/github.sh api 'repos/<owner>/<repo>/git/trees/<ref>?recursive=1' --jq '.tree[] | select(.path | test("<pattern>")) | [.size, .path] | @tsv'

# Lines of one file
scripts/github.sh api 'repos/<owner>/<repo>/contents/<path>?ref=<ref>' -H 'Accept: application/vnd.github.raw+json' | rg -nF -C3 -- '<literal>'

# Folder to search and read on disk
git -c advice.detachedHead=false clone --quiet --depth 1 --branch '<tag>' --filter=blob:none --sparse 'https://github.com/<owner>/<repo>' '<dir>/<repo>'
git -C '<dir>/<repo>' sparse-checkout set '<folder>' '<folder>'

# Commits that changed one file
scripts/github.sh api 'repos/<owner>/<repo>/commits?path=<path>&sha=<ref>' --jq '.[] | [.sha[:9], .commit.committer.date[:10], (.commit.message | split("\n")[0])] | @tsv'

# Issue or pull request with its thread
scripts/github.sh issue view '<number>' --repo '<owner>/<repo>' --json title,state,body,comments \
    --jq '"# \(.title) \(.state)\n\n\(.body)", (.comments[] | "\n## \(.author.login) \(.createdAt[:10])\n\n\(.body)")'

# Wiki pages as Markdown files
git clone --quiet --depth 1 'https://github.com/<owner>/<repo>.wiki.git' '<dir>/<repo>.wiki'
```

Why a line reads as it does comes from commits that added or removed it, searched in a clone that fetches file contents on demand:

```bash
git clone --quiet --filter=blob:none --no-checkout 'https://github.com/<owner>/<repo>' '<dir>/<repo>'
git -C '<dir>/<repo>' log --format='%h %as %s' -S '<literal>' '<ref>' -- '<path>'
```

## [04]-[RELEASES]

Versions come from the registry and changes from tagged notes:

```bash
# Newest versions with publish dates, prereleases included, in any registry
curl -fsS --compressed "https://api.deps.dev/v3alpha/purl/${ jq -rn '"pkg:<type>/<name>" | @uri';}" \
    | jq -r '.package.versions | sort_by(.publishedAt) | reverse[:10][] | [.versionKey.version, .publishedAt[:10], (select(.isDefault) | "stable")] | @tsv'

# Notes naming a term across every release
scripts/github.sh api --paginate 'repos/<owner>/<repo>/releases?per_page=100' \
    --jq '.[] | "\(.tag_name) \(.published_at[:10])" as $release | .body // "" | split("\n")[] | select(contains("<term>")) | "\($release) \(.)"'

# Changelog of a repository without release notes
scripts/github.sh api 'repos/<owner>/<repo>/contents/CHANGELOG.md?ref=<tag>' -H 'Accept: application/vnd.github.raw+json' | rg -n -A20 '^## .*<version>'

# Patch of one file between tags
scripts/github.sh api 'repos/<owner>/<repo>/compare/<old-tag>...<new-tag>' --jq '.files[] | select(.filename == "<path>") | .patch'

# Breaking changes, deprecations, and codemods of an upgrade
ctx7 get-upgrade-guide '/<owner>/<repo>' '<installed-version>' '<target-version>'

# Past nixpkgs versions with the commit that holds each
xh -I -b 'https://search.devbox.sh/v2/pkg' name=='<package>' \
    | jq -r '.releases[] | [.version, .last_updated[:10], (.platforms[] | select(.system == "<system>") | .commit_hash)] | @tsv'
```

- Monorepos spell a tag per package (`<package>@<version>`), and `scripts/library.sh` prints the spelling in its heading
- `ctx7 get-upgrade-guide` prepares a missing guide in the background, and the same command returns it after the wait it prints

## [05]-[SURVEYS]

Public code and repositories compared across many owners:

```bash
# Literal or pattern across public code, (?s) letting . cross lines
xh -I -b POST https://mcp.grep.app 'Accept:application/json, text/event-stream' jsonrpc=2.0 id="$EPOCHREALTIME" method=tools/call 'params[name]=searchGitHub' \
    'params[arguments][query]=(?s)<term>.*<term>' 'params[arguments][useRegexp]:=true' 'params[arguments][language][]=<Language>' \
    | jq -Rr 'ltrimstr("data: ") | fromjson? | .result.content[]?.text'

# Terms sharing a file, some repositories left out
xh -I -b 'https://sourcegraph.com/.api/search/stream' 'Accept:text/event-stream' v==V3 q=='<term> AND <term> lang:<language> -repo:<owner>/<repo> count:30' \
    | jq -Rc 'ltrimstr("data: ") | fromjson? | arrays[] | select(.type == "content") | {repository, path, lines: [.lineMatches[] | [.lineNumber + 1, .line]]}'

# Repositories with stars, last commit, commits since a date, release, and license
scripts/github.sh api graphql --paginate -f q='<words> topic:<topic> language:<language> stars:><n> archived:false' -f since='<YYYY-MM-DD>T00:00:00Z' -f query='
    query($q: String!, $since: GitTimestamp!, $endCursor: String) { search(query: $q, type: REPOSITORY, first: 50, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes { ... on Repository { nameWithOwner stargazerCount description licenseInfo { spdxId } latestRelease { tagName }
            defaultBranchRef { target { ... on Commit { committedDate history(since: $since) { totalCount } } } } } }
    } }' --jq '.data.search.nodes[] | [.nameWithOwner, .stargazerCount, (.defaultBranchRef.target | .committedDate[:10], .history.totalCount),
        .latestRelease.tagName, .licenseInfo.spdxId, .description] | @tsv'

# One question across up to 4 libraries
ctx7 search '<question>' --library '<library>' --library '<library>' --language '<language>'
```

- Public code search answers one request among concurrent ones sharing an `id` and times out its siblings, so each call sends its own `id`
- Repository search returns at most 1000 rows per query, so a wider topic splits by star range or creation date
- Commits since a date tell an active repository, as a push to any branch moves `pushedAt`
- Sourcegraph leaves out forks and archived repositories until a query adds `fork:yes` or `archived:yes`
- `scripts/github.sh search code` reads default branches and files under 384 KB, and a burst of calls answers HTTP 403 until the minute ends
- Candidates are judged by files read from a sparse clone, as stars and descriptions say little about code
