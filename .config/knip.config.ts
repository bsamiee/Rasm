import { globSync } from 'node:fs';
import { dirname, join, relative } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { escapeGlob, readCachedProjectGraph } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { Mod } from '@rasm/claude-harness/plugin/mod';
import { claudeCodePlugin } from '@rasm/claude-harness/plugin/vite.node';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Manifest } from '@rasm/web-extension/manifest';
import { chromeExtension } from '@rasm/web-extension/vite.node';
import { Array, Cause, Effect, FileSystem, Function, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Yaml } from 'effect/encoding';
import type { KnipConfiguration, WorkspaceProjectConfig } from 'knip';
import { defineConfig } from 'knip/config';
import ts from 'typescript';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUILTIN_IGNORED = new Set(['@types/node', 'knip', 'typescript']);
const DECLARATIONS = /\bd\.[cm]?ts\b/v;
const PACKAGE = /^(?!node:)(?<name>(?:@[^\/]+\/)?[^#.\/][^\/]*)/v;

// --- [MODELS] --------------------------------------------------------------------------

const NxConfig = Schema.fromJsonString(
    Schema.Struct({
        conformance: Schema.optionalKey(Schema.Unknown),
        plugins: Schema.Array(Schema.Union([Schema.String, Schema.Struct({ plugin: Schema.String, options: Schema.optionalKey(Schema.Struct({ compiler: Schema.optionalKey(Schema.String), oxlintConfig: Schema.optionalKey(Schema.String), stylelintConfig: Schema.optionalKey(Schema.String) })) })])),
    }),
);

const PackageManifest = Schema.fromJsonString(NxWorkspace.Dependencies);

const PnpmWorkspace = Schema.Struct({ pnpmfile: Schema.optionalKey(Schema.String) });

const decodeNxConfig = Schema.decodeEffect(NxConfig);
const decodePnpmWorkspace = Schema.decodeUnknownEffect(PnpmWorkspace);
const decodePackageManifest = Schema.decodeEffect(PackageManifest);

// --- [OPERATIONS] ----------------------------------------------------------------------

const concat = <A>(left: A | readonly A[] | undefined, right: A | readonly A[] | undefined): A[] | undefined => (left === undefined && right === undefined ? undefined : [...Array.ensure(left ?? []), ...Array.ensure(right ?? [])]);
const joined = (left: WorkspaceProjectConfig, right: WorkspaceProjectConfig): WorkspaceProjectConfig => ({ ...left, ...right, entry: concat(left.entry, right.entry), project: concat(left.project, right.project), ignoreDependencies: concat(left.ignoreDependencies, right.ignoreDependencies) });

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(() =>
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const top = dirname(import.meta.dirname);
        const suffixes = { manifests: Mod.manifest, extensionManifests: Manifest.file, packages: 'package.json', hostings: 'hosting.config.ts', tsconfigs: 'tsconfig.json', vitestConfigs: 'vitest.config.ts', corpora: 'fixtures/README.md', manifestTypes: 'package.d.json.ts' } as const;
        const [nxConfig, { pnpmfile }, tracked] = yield* Effect.all(
            [
                fs.readFileString(join(top, 'nx.json')).pipe(Effect.flatMap(decodeNxConfig)),
                fs.readFileString(join(top, 'pnpm-workspace.yaml')).pipe(
                    Effect.flatMap((text) => Effect.fromResult(Yaml.parse(text))),
                    Effect.flatMap(decodePnpmWorkspace),
                ),
                Effect.promise(() =>
                    globWithWorkspaceContext(
                        top,
                        Record.values(suffixes).map((file) => `**/${file}`),
                    ),
                ),
            ],
            { concurrency: 'unbounded' },
        );
        const { manifests, extensionManifests, packages, hostings, tsconfigs, vitestConfigs, corpora, manifestTypes } = Record.map(suffixes, (suffix) => tracked.filter((file) => file === suffix || file.endsWith(`/${suffix}`)));
        const typescript = Array.findFirst(nxConfig.plugins, (entry) => (Predicate.isObject(entry) && entry.plugin === '@rasm/nx-typescript' ? Option.fromUndefinedOr(entry.options) : Option.none()));
        const roots = new Set(packages.map(dirname));
        const tsconfigRoots = new Set(tsconfigs.map(dirname));
        const workspaceOf = (root: string): string => (root === '.' || roots.has(root) ? root : workspaceOf(dirname(root)));
        const benchmarkInputs = corpora
            .map(dirname)
            .filter((at) => roots.has(dirname(at)))
            .map((at): readonly [string, WorkspaceProjectConfig] => [dirname(at), { project: ['**/*!', `!${relative(dirname(at), at)}/**`] }]);
        const plugins = manifests.map((manifest) => join(manifest, relative(Mod.manifest, '.'))).filter((root) => roots.has(root));
        const entries = yield* Effect.forEach(
            plugins,
            (root) =>
                Effect.gen(function* () {
                    const modules = yield* claudeCodePlugin.modules(join(top, root)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Record.empty<string, string>())));
                    const files = yield* claudeCodePlugin.files(join(top, root));
                    return [
                        root,
                        {
                            entry: Record.values(modules)
                                .map((module) => relative(join(top, root), module))
                                .concat(files),
                        },
                    ] as const;
                }),
            { concurrency: 'unbounded' },
        );
        const extensions = yield* Effect.filterMapEffect(
            extensionManifests,
            (file) => {
                const owner = workspaceOf(dirname(file));
                return chromeExtension.entries(join(top, dirname(file))).pipe(Effect.map((sources) => Result.fromOption(sources, Function.constVoid).pipe(Result.map((found) => [owner, { entry: found.map((source) => relative(join(top, owner), source)) }] as const))));
            },
            { concurrency: 'unbounded' },
        );
        // TypeScript resolves a JSON import to its `.d.json.ts`, and knip to the JSON file
        const typedManifests = manifestTypes.map((file): readonly [string, { readonly entry: string[] }] => [dirname(file), { entry: [suffixes.manifestTypes] }]);
        const webApps = hostings
            .map(dirname)
            .filter((root) => roots.has(root))
            .map((root): readonly [string, { readonly entry: string[] }] => [root, { entry: ['server/main.ts'] }]);
        const graph = yield* Effect.try({ try: () => readCachedProjectGraph(), catch: (cause) => new Cause.UnknownError(cause, 'knip reads the project graph Nx caches when it runs this target') });
        const consumed = Array.groupBy(
            Record.values(graph.nodes)
                .filter(({ data }) => !tsconfigRoots.has(data.root))
                .flatMap(({ data }) => Record.values(data.targets ?? {}).flatMap(({ inputs = [] }) => inputs.flatMap((input) => (Predicate.isString(input) || !('externalDependencies' in input) ? [] : input.externalDependencies)).map((dependency) => ({ workspace: workspaceOf(data.root), dependency })))),
            Struct.get('workspace'),
        );
        const targetIgnores = yield* Effect.filterMapEffect(
            Record.toEntries(consumed),
            ([workspace, rows]) =>
                fs.readFileString(join(top, workspace, 'package.json')).pipe(
                    Effect.flatMap(decodePackageManifest),
                    Effect.map((manifest) => new Set(NxWorkspace.Dependencies.names(manifest))),
                    Effect.map((declared) => Array.dedupe(rows.map(Struct.get('dependency'))).filter((dependency) => declared.has(dependency) && !BUILTIN_IGNORED.has(dependency))),
                    Effect.map((deps) => (Array.isReadonlyArrayNonEmpty(deps) ? Result.succeed([workspace, { ignoreDependencies: deps }] as const) : Result.failVoid)),
                ),
            { concurrency: 'unbounded' },
        );
        const packagesOf = (files: readonly string[]) =>
            Effect.forEach(files, (file) => fs.readFileString(join(top, file)), { concurrency: 'unbounded' }).pipe(Effect.map((texts) => new Set(texts.flatMap((text) => ts.preProcessFile(text).importedFiles.flatMap(({ fileName }) => Array.fromNullishOr(PACKAGE.exec(fileName)?.groups?.['name']))))));
        const declarationIgnores = yield* Effect.filterMapEffect(
            Record.values(graph.nodes).filter(({ data }) => roots.has(data.root) && tsconfigRoots.has(data.root)),
            ({ data: { root, targets = {} } }) =>
                Effect.all({
                    named: packagesOf(Record.values(targets).flatMap(({ outputs = [] }) => outputs.filter((output) => DECLARATIONS.test(output)).flatMap((output) => globSync(output.replace('{workspaceRoot}/', '').replaceAll('{projectRoot}', root), { cwd: top })))),
                    imported: Effect.promise(() => globWithWorkspaceContext(top, [`${escapeGlob(root)}/**/*.{ts,tsx,mts,cts}`])).pipe(Effect.flatMap(packagesOf)),
                    declared: fs.readFileString(join(top, root, 'package.json')).pipe(
                        Effect.flatMap(decodePackageManifest),
                        Effect.map((manifest) => new Set(NxWorkspace.Dependencies.names(manifest, ['dependencies', 'devDependencies'])).difference(new Set(NxWorkspace.Dependencies.names(manifest, ['peerDependencies'])))),
                    ),
                }).pipe(
                    Effect.map(({ named, imported, declared }) => [...named.difference(imported).intersection(declared)]),
                    Effect.map((deps) => (Array.isReadonlyArrayNonEmpty(deps) ? Result.succeed([root, { ignoreDependencies: deps }] as const) : Result.failVoid)),
                ),
            { concurrency: 'unbounded' },
        );
        const optionOf = (key: 'compiler' | 'oxlintConfig' | 'stylelintConfig') =>
            typescript.pipe(
                Option.flatMap((options) => Option.fromUndefinedOr(options[key])),
                Option.toArray,
            );
        return {
            include: ['files', 'subpaths', 'dependencies', 'unlisted', 'binaries', 'unresolved', 'exports', 'types', 'enumMembers', 'namespaceMembers', 'duplicates', 'catalogReferences', 'cycles'],
            treatConfigHintsAsErrors: true,
            treatTagHintsAsErrors: true,
            ignoreBinaries: ['clang-tidy', 'uv', 'xcode-select'],
            ignoreDependencies: ['@effect/language-service', 'adobe', Mod.module],
            cycles: { dynamicImports: true },
            rules: { cycles: 'error' },
            oxlint: { config: optionOf('oxlintConfig') },
            ...(pnpmfile !== undefined && { pnpm: { entry: [pnpmfile] } }),
            stylelint: { config: optionOf('stylelintConfig') },
            compilers: {
                css: (text: string) =>
                    [...text.replaceAll(/\/\*[\s\S]*?\*\//gv, '').matchAll(/@import\s+(?:url\(\s*)?(?:["'](?<imp>[^"']+)["']|(?<impBare>[^\s"'\)]+))\s*\)?|url\(\s*["']?(?<asset>(?:@[^\s"'\)\/]+\/|(?!data:|https?:|[#.\/])[^\s"'\).\/:]+\/)[^\s"'\)]+)["']?\s*\)/gv)]
                        .flatMap(({ groups }) => Array.fromNullishOr(groups?.['imp'] ?? groups?.['impBare'] ?? groups?.['asset']))
                        .map((specifier) => `import '${specifier}';`)
                        .join('\n'),
            },
            ignoreIssues: { 'products/apps/chrome/{mezrab,varaq}/package.json': ['subpaths'] },
            wrangler: { entry: ['cloudflare.config.ts', '**/*.worker.ts', '**/*.entry.ts'] },
            workspaces: Record.union(
                {
                    '.': { entry: vitestConfigs.filter((file) => !roots.has(dirname(file))), project: [], ignoreDependencies: ['@rasm/extendscript', 'dprint', 'dprint-plugin-malva', 'dprint-plugin-markup', 'oxfmt', ...optionOf('compiler'), ...(nxConfig.conformance === undefined ? [] : ['@nx/conformance'])] },
                    'products/apps/adobe/atelier/server': { ignoreDependencies: ['es5-shim'] },
                    'tests/support/typescript/bench': { entry: ['provider.config.ts', 'browser-provider.ts'] },
                },
                Record.map(
                    Array.groupBy([...entries, ...extensions, ...webApps, ...targetIgnores, ...declarationIgnores, ...benchmarkInputs, ...typedManifests], ([root]) => root),
                    (rows) => Array.reduce(rows, {}, (held: WorkspaceProjectConfig, [, derived]) => joined(held, derived)),
                ),
                joined,
            ),
        } satisfies KnipConfiguration;
    }).pipe(Effect.provide(layer), Effect.runPromise),
);
