# [TYPESCRIPT]

pnpm workspace layout, compiler configuration, Vitest suites, and package publishing for TypeScript projects Nx manages.

[GUIDES]:

| [INDEX] | [GUIDE]                               | [COVERS]                                                                        |
| :-----: | :------------------------------------ | :------------------------------------------------------------------------------ |
|  [01]   | [Compiler](typescript/Compiler.md)    | Native `tsc` and `tsgo`, `@effect/tsgo`, flags, checker cost, decorators        |
|  [02]   | [Node](typescript/Node.md)            | Type stripping, `.node.ts` boundaries, built-ins, `Zip`, flags, `@types/node`   |
|  [03]   | [Effect](typescript/Effect.md)        | Unstable and experimental modules of `effect` and `@effect/*`, usage rules      |
|  [04]   | [Reference](typescript/TypeScript.md) | Inference, codecs, Effect graphs, declaration emit, package resolution, runtime |
|  [05]   | [Naming](Naming.md)                   | Identifier, file, and error naming rules enforced by Oxlint                     |

## [01]-[STANDARDS]

Shared tools and package selection belong to the workspace root.
- Packages join through folders matching `pnpm-workspace.yaml` `packages` globs and import siblings through `node_modules` links and `exports`
- `libs/typescript/web/` holds browser and web-server capabilities naming no vendor, one concept per folder named `@rasm/web-<concept>`
- `@rasm/web-motion` moves HTML boxes and `<svg>` roots, which lays out no frame. Moving a mark inside an `<svg>` lays out each one
- Such marks animate `opacity`, `clip-path`, colors or `stroke-dashoffset`
- `track` of `@rasm/web-interaction` listens for every pointer event of a page at its first use, as WebKit styles all elements again once another type joins
- Components name their parts by class (`.part-<name>`, which `Part` writes), as engines keep rules by class and test each attribute rule on every element with that attribute
- Declare imported or resolved dependencies in each member's `package.json`, including test tools
- Keep shared versions in `pnpm-workspace.yaml` and project targets under `nx` in `package.json`
- Root `devDependencies` hold shared tools, workspace Nx plugins, and `types` packages root config files load
- Each `node_modules` links to one copy of a package per version and peer set in pnpm's store
- Every checkout shares that store, so an install script can run beside another checkout's
- Root `package.json` sets `"nx": { "includedScripts": [] }` so `prepare` never becomes an Nx target
- Upstream artifact aggregates (`build`, `codegen`) omit `params: 'forward'` so heterogeneous tools never leak CLI flags

| [INDEX] | [SPECIFIER]       | [PUBLISHED_AS]        | [USE]                                                         |
| :-----: | :---------------- | :-------------------- | :------------------------------------------------------------ |
|  [01]   | `workspace:*`     | Exact sibling version | `dependencies` of packages released together, private members |
|  [02]   | `workspace:^`     | Caret range           | Sibling `peerDependencies`, consumers stay unpinned           |
|  [03]   | `catalog:`        | Catalog version       | Default for external dependencies                             |
|  [04]   | `catalog:peers`   | Catalog range         | Peer dependency on host packages (`effect`, frameworks)       |
|  [05]   | `catalog:workers` | Patch range           | Stable Vitest releases supported by the Cloudflare pool       |

- Default catalog entries pin versions. The `peers` catalog holds ranges. `catalogMode: strict` enforces catalog use on `pnpm add`
- Workspace packages replacing a published one are imported by their own name. An alias (`workspace:<package>@*`) stays only while another package imports the old name, as a published alias installs a second copy with state of its own
- `pnpm pack` and `pnpm publish` resolve catalog and workspace specifiers for consumers
- Runtime imports go in `dependencies`, and peers the package imports repeat in `devDependencies`
- Packages declare as peers the consumer packages their declarations or Nx targets need
- `peerDependenciesMeta.<name>.optional` marks subpath peers and tools a target probes for
- `npm:` installs the native and classic TypeScript compilers together. `infra` links generated Pulumi SDKs with `link:`

## [02]-[MANIFESTS]

Published libraries expose their source modules directly in the workspace.

```json
{
    "name": "@scope/<package>",
    "version": "0.1.0",
    "description": "<what the package provides>",
    "files": ["dist/**/*.js", "dist/**/*.d.ts"],
    "type": "module",
    "sideEffects": false,
    "imports": { "#/*": "./*.ts" },
    "exports": {
        "./<module>": "./<module>.ts",
        "./package.json": "./package.json"
    },
    "devDependencies": { "effect": "catalog:" },
    "peerDependencies": { "effect": "catalog:peers" }
}
```

- Release tooling owns `version`. Private projects set `private: true` and omit the release version and tarball allowlist
- Write a specific `description` without an opening article or trailing period
- Sort public subpaths with `./package.json` last. Nx and lint plugins expose their entry at `.`. Omit legacy `main`, `module` and top-level `types`
- Map each public module to its source with a host suffix (`.node.ts`, `.browser.ts`, `.workerd.ts`, `.es5.ts`) where one host alone loads it
- Shader sources take `.gpu.ts`
- List specific export conditions such as `workerd` before `default`
- Add `imports` only for paths the package uses. Internal `#/` imports omit `.ts` and keep asset extensions (`.json`, `.css`, `.svg`)
- `@rasm/vite/workspace` resolves queries such as `#/style.css?inline`. Oxlint enforces internal import spelling and Knip flags unused mappings
- Use `sideEffects: false` for pure modules. List registration files (`host.*`) and asset globs (`./styles/*.css`) when importing them has effects
- `os` states the systems a package runs on, where its suites, generated files and tarball belong. Every system compiles and lints it
- Programs reading sources one system alone writes read a tracked copy `nx upgrade <project>` rewrites there (`libs/typescript/macos/darwin/sdk.ts`)
- Keep `nx` for metadata and target options that Nx cannot infer

## [03]-[TSCONFIG]

Root configs hold one TypeScript program per runtime, and packages hold none. Vite and Vitest strip types, so Nx runs type checking separately.

| [INDEX] | [CONFIG]                               | [LISTS]                                                                  |
| :-----: | :------------------------------------- | :----------------------------------------------------------------------- |
|  [01]   | `tsconfig.json`                        | References to every runtime config with `files: []`                      |
|  [02]   | `.config/typescript/base.json`         | Options every runtime extends, with those of the Effect service          |
|  [03]   | `.config/typescript/universal.json`    | Shared library code with Web Worker globals                              |
|  [04]   | `.config/typescript/browser.json`      | Web page libraries and apps, browser tests and benchmarks                |
|  [05]   | `.config/typescript/extension.json`    | Chrome extensions                                                        |
|  [06]   | `.config/typescript/workerd.json`      | Cloudflare Workers and their tests                                       |
|  [07]   | `.config/typescript/node.json`         | Node libraries, sidecar JS, tests, `*.{node,config}.ts` and `codegen.ts` |
|  [08]   | `.config/typescript/page.json`         | Node code reading page or extension types (Playwright, DOM replacements) |
|  [09]   | `.config/typescript/extendscript.json` | `*.es5.ts` for ExtendScript                                              |
|  [10]   | `.config/typescript/uxp.json`          | UXP plugins and each shared library they load                            |
|  [11]   | `.config/typescript/mod.json`          | Claude Code Mods, their generated host declarations and tests            |
|  [12]   | `@rasm/uxp/tsconfig.base.json`         | Published UXP options, extending nothing outside the tarball             |

Each check compiles the files one project owns under each runtime listing them:
- Files take their runtime from their folder or suffix, and each runtime that lists a file checks it
- Only the first runtime in dependency order emits the file
- Runtimes list in `references` those holding files their own files import. An import of a file in any other runtime of the package fails with TS6307
- Projects receive the ambient declarations (`*.d.ts`) of the packages they depend on, and of no other package
- Generators (`codegen.ts`) run in Node, are checked with their project and stay out of its output and tarball
- Suites and their helpers under `tests/` compile as Node code, and a suffix (`.browser`, `.cases`, `.workerd`, `.spec`, `.media`) moves a file to its host
- `*-cases.ts` under `tests/libs/typescript` hold cases Node and Worker suites share, checked in both
- `include` patterns with a wildcard in their last part match files alone, so a set of folders ends in `/**/*` (`*-plugin/**/*`)
- Files for one host in a package other hosts load take that host's suffix, which its config lists as a pattern
- Packages of one runtime take an `include` line for their folder there and an `exclude` line in `universal.json`
- Packages under `libs/typescript/web` compile as page code, and take that `exclude` line once they name a page's globals
- Modules of a plug-in package that Node reads too stand under `files` in `universal.json`, which its `exclude` lines leave in
- Nx hashes the first of a root `tsconfig.base.json` and `tsconfig.json` into every task of every language, so options sit outside both
- Builds hash the configs their programs reach without editor plugins, and of `files`, `include` and `exclude` the entries that can match a file of the project or of a dependency
- Oxlint reads the full configs, including plugins
- Editors and Oxlint pick a file's program through the references of `tsconfig.json`, which requires `composite` in each runtime

| [INDEX] | [OPTION]                             | [VALUE]                   | [REASON]                                                        |
| :-----: | :----------------------------------- | :------------------------ | :-------------------------------------------------------------- |
|  [01]   | `target` / `lib`                     | `esnext` / `["esnext"]`   | Matches Node ESM runtime and unlowered syntax                   |
|  [02]   | `module`                             | `nodenext`                | Models Node resolution, which published libraries have to meet  |
|  [03]   | `composite`                          | `true`                    | Lets the solution reference each runtime                        |
|  [04]   | `declarationDir`                     | `.cache/.build/tsc`       | Keeps declarations out of the sources                           |
|  [05]   | `verbatimModuleSyntax`               | `true`                    | Enforces type-only imports and implies `isolatedModules`        |
|  [06]   | `erasableSyntaxOnly`                 | `true`                    | Refuses syntax Node type stripping rejects (`enum`, namespaces) |
|  [07]   | `exactOptionalPropertyTypes`         | `true`                    | Distinguishes absent keys from `undefined`                      |
|  [08]   | `noUncheckedIndexedAccess`           | `true`                    | Adds `undefined` to index reads                                 |
|  [09]   | `noPropertyAccessFromIndexSignature` | `true`                    | Requires bracket access on index signatures                     |
|  [10]   | `types`                              | Per runtime, default `[]` | Scopes ambient globals (`node`, `@cloudflare/workers-types`)    |

- Defaults stay omitted (`strict`, `moduleResolution`, `isolatedModules`, `esModuleInterop`, `moduleDetection`, `declarationMap`)
- Root `devDependencies` hold each package `types` names, as root configs resolve it from the root `node_modules`
- UXP plugins inherit `@adobe-uxp-types/uxp/with-protocol` from the published options
- ExtendScript compiles with `lib: ["es5"]` over ES3 with `es5-shim` and `es5-sham`; Vite and swc targets derive from `UxpManifest.engine`
- Worker configs import constructors from `@cloudflare/config/public`. Run `nx codegen <project>` to write `.cloudflare/types/index.d.ts`
- `@rasm/claude-mods:codegen` writes `generated/`. Only the Mod program loads its globals. Vite and the generator run in Node
- Dependencies leaking a runtime's types through a reference directive are patched in `.config/patches/pnpm/`
- Type packages an imported declaration needs and no runtime loads go in an ambient `*.d.ts` of the package importing it (`emscripten.d.ts`)

## [04]-[TESTING]

`@rasm/testing/vitest/config` declares projects, and `@rasm/nx-vitest` infers targets from Vitest's resolved config.

[PROJECTS]:
- Root `vitest.config.ts` discovers packages with `*.test.ts` under `tests/{libs,products,tools,support,e2e}/`
- `tests/benchmarks/typescript/vitest.config.ts` discovers packages with `*.bench.ts`
- Package manifests supply project names. Packages holding `*.browser.test.ts` get a browser project beside their Node project
- Packages needing Vite plugins or Workers state them in a `vitest.config.ts` of their own, over the same settings

```ts
export default vitestConfig(import.meta.dirname, {
    projects: { browser: { plugins: [uiVite()] }, workers: { plugins: [cloudflareTest({ config: true })] } },
});
```

- `projects` takes the options of `node`, `browser` and `workers`, and any other project a package names with its `include`
- Packages drawing with `TestHost` run their Node suites a second time with each render last, which fails a step that leans on when one runs
- Packages whose `os` leaves out the current system stay out of Vitest's project list, and of direct runs with it
- `@rasm/nx-vitest` still states rows for such a package, from the workspace's package list, as rows the executor ends
- Such a package belongs to the nearest configuration above it and takes the projects that configuration gives its other packages
- Projects with a `metadata.host` other than `browser` run their suite as `test-host`, uncached
- Hybrid Vitest and Playwright projects run both under `test`, each in its own task
- `playwrightConfig(import.meta.dirname, options)` runs every case in Chromium and those tagged `@engines` in each extra engine, with no retries
- Direct runs write results, HTML reports and store media under `.artifacts/playwright/<package>/`. Nx supplies the project folder in `PLAYWRIGHT_OUTPUT_DIR`
- For scripts, import `chromium` from `playwright-core` at the workspace root. Its default `launch()` uses the headless shell
- `test` of `@rasm/testing/playwright/test` fails a case on a problem its pages report, unless `problems.expect(/<pattern>/v)` states it
- `appTest(serve)` of `@rasm/testing/playwright/app-test` starts an app once per worker, and a line the app writes is a problem too

[RUNS]:
- Node projects load `global-setup.ts` and `setup.ts` of their package, or the module its `imports` name as `#/global-setup` or `#/setup`, and each test file runs in a fork of its own
- `isolate: false` stays unset, as a module mock (`vi.mock`) binds only modules loaded after it and stays bound in the files that follow
- Shared settings restrict snapshot writes and restore mocks, stubs, and randomness
- Tests and hooks have 30 seconds, and 5 minutes in packages declaring `testcontainers`, whose first run pulls an image
- Lines a passing case, Vite or a process of the run prints fail that run, so a case expecting one reads it (`TestConsole.logLines`, `vi.spyOn`). The test clock's warning of a case that may hang is left out, as a passing case did not
- `expect.poll` waits half of those 30 seconds, so its message arrives before the case is stopped
- `provideScoped(key, start)` of `@rasm/testing/provide-scoped` is a `setup` holding one scoped effect for a run (a container, a compiler server)
- Files read its value by `inject(key)`, typed `Effect.Success<typeof start>` in `ProvidedContext` of `vitest`, and open a database or bucket each
- Direct Vitest runs write attachments under `.artifacts/vitest/<config owner>/`. Nx assigns attachments per project
- Browser screenshots and optional Playwright traces go under `.artifacts/vitest/<package>/`

[REGRESSIONS]: Each fault gets one case, red on that fault first, that catches the faults around it as well:
- Operations that depend on their order run beside a plain model, over steps `it.effect.prop` draws and shrinks to the few that fail
- Something other than the code under test reads each result (`qpdf`, a browser's layout, a second engine)
- Steps hold numbers that wrap around what exists (`page % pages.length`), so every drawn order runs
- Breaks seeded in the code show whether the steps reach it, and a break that stays green names a step the case lacks
- `documents/pdf/document.test.ts` holds the example below over five kinds of file, with reopening, arranging and naming as further steps

```ts
const Step = Schema.TaggedUnion({ Turn: { page: Schema.Natural }, Write: { member: Schema.Literals(['bytes', 'save']) } });

it.effect.prop(
    'writes the pages a plain list holds after any edits and writes',
    { steps: Arbitrary.array(Arbitrary.schema(Step), { maxLength: 8 }) },
    Effect.fnUntraced(function* ({ steps }) {
        const document = yield* samplePdf({}, {}, {});
        const turnPage = (page: number) => Effect.scoped(Effect.flatMap(document.page(page), (opened) => opened.rotate(90)));
        yield* Effect.reduce([...steps, Step.cases.Write.make({ member: 'bytes' })], () => [0, 0, 0], (turns, step) =>
            Step.match(step, {
                Turn: ({ page }) => Effect.as(turnPage(page % 3), turns.map((turn, at) => (at === page % 3 ? (turn + 90) % 360 : turn))),
                Write: Effect.fnUntraced(function* ({ member }) {
                    const read = yield* qpdf(yield* member === 'bytes' ? document.bytes : document.save());
                    assert.deepStrictEqual([0, 1, 2].map((page) => read('pages', page, 'object', '/Rotate') ?? 0), turns);
                    return turns;
                }),
            }),
        );
    }),
);
```

[INTERFACES]: `@rasm/testing/web/<name>` holds each helper a case drives a page with, under its name in kebab case:
- Browser suites run in Chromium, Firefox and WebKit, and a file naming engines (`<module>.chromium.webkit.browser.test.ts`) runs in those alone
- WebKit on Linux names itself a Mac in its user agent, so pages expect Meta there while `ControlOrMeta` presses Control
- Named states of a component sit in `<module>.cases.ts` beside its suites, as `Case.make` of `effect/ui/testing`
- Register all named states in one suite with `await NamedStates.suite(import.meta.glob('./**/*.cases.ts'))`
- It presses each button and answers what blocks a person, lays out each frame, travels under reduced motion or leaves a listener behind
- `openCase(state)` mounts a named state and drives it by pointer, keys, focus and its outputs
- `DeviceInput` sends touch, dropped files, input methods and keys of other layouts to Chromium alone, so its cases sit in a file naming it
- Firefox can refuse full screen while other pages run beside a case, so cases read `document.fullscreenElement` and compare with that answer
- `emulateMedia` sets color scheme, reduced motion, contrast or forced colors until its scope ends, then gives an outer scope its values back
- It goes on once the page has heard the change, and fails where an engine keeps its answer
- `animationsOf(root).seek` pauses what moves under an element at `{ progress: 0.5 }` or `{ elapsed: '120 millis' }`, and fails where nothing moves
- `animationsOf(root).finish` ends it and returns once the page has its events (`transitionend`)
- `pixelsOf(element)` reads drawn colors by `at(x, y)`, and refuses an element `page.viewport` cannot hold
- `countLayouts(work)` answers how many layouts Chromium ran during an effect, so a case holds an animation to none
- `scanAccessibility(target)` answers each part of an element or locator that breaks WCAG 2.2 AA or that axe could not decide
- Cases state an undecided element (`outcome: 'incomplete'`) in their expected value once its pixels or its behavior were looked at
- Scans end every finite animation first, so a case pauses one that closes what its scan reads
- `tests/support/typescript/workbench` serves each state under `tests/libs/typescript/web` at `/__workbench/<Component>/<state>`
- Workbench query parameters become attributes of the page's root element (`?dir=rtl&lang=fa&style=color-scheme:dark`)

[BUILT_APPS]: `@rasm/testing/server/<name>` starts what an app's build wrote, cold as production does:
- Apps run one list of cases on each built host, as Vitest's own pool loads an app into a Worker already running
- `builtApp(import.meta.resolve('<package>/package.json'))` of `@rasm/testing/built-app` answers the `root` of an app or extension and the `outDir` of its build
- `startApp({ outDir, bundle: App.bundle, env })` starts a built Node server on a free port
- `startWorkerd({ root, state, env })` starts a built Worker in `workerd` over a copy of its output
- Both answer a `client` for that address and the lines their app wrote (`takeLines`), and a line no case reads fails its case
- `implicitDependencies` of a suite names its app, so `test` builds that app first

[CLAUDE_CODE]: `@rasm/testing-claude-mods/<name>` runs a built plugin in Claude Code itself, headless and without an account:
- `HeadlessSession.make({ plugins })` starts a session over plugin folders, and `prompt(text)` answers the reply to one prompt or `/<command>`
- `serveModel(answer)` stands in for the API and hands each request over as `unanswered`, all text since the model's last reply
- Reports of background work reach the model as a later request, so a case reads them from `requests` in place of a reply
- Suites of a plugin sit in `tests/e2e/<plugin>` and read its build under `.artifacts/vite/`

[NX_PLUGINS]:
- `Workspace.it` of `@rasm/testing-nx/workspace` gives each case its own `process.env`, home, temporary folder and Nx root
- Nx cases marked `concurrent` run side by side and await tools through `workspace.run`, as `execFileSync` stops every case of its file
- Cases that spy on a global (`console`, `fetch`, `process.platform`) or ask Nx for affected tasks stay sequential, as one process holds that state
- `workspace.printed` holds what `execute` and `batch` of a case printed, child processes included, and a failing case shows it
- `shareTools()` as `setup` of an Nx package keeps one NuGet and uv store for a run, and `shareTools.dotnet` adds a compiler server
- Nx cases have 2 minutes in place of the shared 30 seconds, as a full run leaves each a part of the machine and the limit only ends a hang
- Runs with `shareTools` start as many cases at once as Vitest has workers, across all their files

[ADOBE]:
- `@rasm/testing-adobe/contracts/<application>` holds cases for fakes (`onFake`), and `tests/e2e/atelier` runs them in the app (`inApplication`)

[BENCHMARKS]:
- `@rasm/nx-vitest` infers `bench` where `*.bench.ts` files match and runs benchmarks serially without task caching
- `@rasm/nx-typescript` infers `bench` on dependents of `benchHarness.package`, running `entry`
- `bench` holds one configuration per mode `entry` exports in `modes` and compares with the merge base by default

## [05]-[PUBLISHING]

| [INDEX] | [PRODUCT]         | [BUILD]                          | [CHECK]                                  |
| :-----: | :---------------- | :------------------------------- | :--------------------------------------- |
|  [01]   | Published package | One `.js` and `.d.ts` per source | Compiler diagnostics, Oxlint and publint |
|  [02]   | Private package   | None, Node reads sources         | Compiler diagnostics and Oxlint          |
|  [03]   | Vite application  | `vite build`                     | Compiler diagnostics and Oxlint          |

- Published packages compile in `build` and others in `check--typescript`, which writes declarations once no diagnostic is left
- Private packages write them under `.cache/.build/tsc/<project>/dist`
- Programs read the declarations of dependencies, and dependents hash them, so an edit to a function body reruns its own project alone
- Each batch shares one compiler process per solution and compiler package
- `build` of a hosted web app writes its Cloudflare Worker and Node server from one client bundle
- Package `files` allowlists include JavaScript, declarations and any required assets, schemas or executables
- Nx rewrites module paths in `exports`, `imports`, `bin`, `main`, `module` and `sideEffects` in the staged manifest
- Declaration and asset paths stay intact
- `pack` writes one `<name>.tgz`
- Its key covers package files, dependency products, sibling versions, referenced catalog entries and root package metadata
- `publint` and releases alone depend on `pack`
- `pack` fills missing `license` and `repository` from the root manifest and derives the inherited `repository.directory` from the package path
- Taraz plugins derive rule links from their source repository fields
- `pnpm-workspace.yaml` sets public access. Keep `publishConfig` for package-specific behavior such as `executableFiles` on the Swift analyzer
- Import `defineConfig` from `vite` in each product so TypeScript names `UserConfig` through the local package
- Add each host [preset](https://vite.dev/guide/api-plugin#plugins-config) as one item in `plugins` (`defineConfig({ plugins: [modVite()] })`)
- Presets supply host defaults in their `config` hooks. Products set their own options alongside `plugins`
- `@rasm/vite/build-defaults` fails a build on any warning Rolldown or Vite raises while bundling and its `allow` does not accept
- `@rasm/vite/emit-files` fails a build where one pattern of a selection matches no file
- Add `@rasm/vite/workspace` for a cache under `CACHE_DIR` when the preset omits it
- Its source maps name workspace files from the root and installed files from their `node_modules`, so every machine writes one map
- `@rasm/vite/single-executable` sets `noExternal: true`, and defaults to `target: 'esnext'` and `mangle: false`
- `node: { env }` of that plugin names the variable holding the Node binary it packs, which joins the build's inputs
- `@rasm/vite/nx-task` states what Nx cannot read from a config: any input Nx takes, outputs and the ready signal
- VFS assets use `Zip`, and external source maps use `--enable-source-maps`
