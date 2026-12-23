import { basename, dirname, join, relative, resolve } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { getOutputsForTargetAndConfiguration, readCachedProjectGraph, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, globWithWorkspaceContext, readNxJsonFromDisk } from '@nx/devkit/internal';
import { Mod } from '@rasm/claude-harness/plugin/mod';
import { claudeCodePlugin } from '@rasm/claude-harness/plugin/vite.node';
import { Generator } from '@rasm/nx/generator';
import { NxWorkspace, WorkspaceDependencies } from '@rasm/nx/workspace';
import { Manifest } from '@rasm/web-extension/manifest';
import { chromeExtension } from '@rasm/web-extension/vite.node';
import { Array, Cause, Effect, FileSystem, Formatter, Function, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Yaml } from 'effect/encoding';
import type { KnipConfiguration, WorkspaceProjectConfig } from 'knip';
import { defineConfig } from 'knip/config';
import ts from 'typescript';

// --- [VALUES] --------------------------------------------------------------------------

const BUILTIN_IGNORED = new Set(['@types/node', 'knip', 'typescript']);
const DECLARATION = /\.d\.[cm]?ts$/v;
const PACKAGE = /^(?!node:)(?<name>(?:@[^\/]+\/)?[^#.\/][^\/]*)/v;
const SCRIPT = /\.[cm]?ts$/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePackageManifest = Schema.decodeEffect(Schema.fromJsonString(WorkspaceDependencies));
const decodePnpmWorkspace = Schema.decodeUnknownEffect(Schema.Struct({ pnpmfile: Schema.optionalKey(Schema.String) }));
const Emitted = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.String)));
const decodeEmitted = Schema.decodeUnknownOption(Schema.Struct({ emitted: Schema.String }));
const decodeTypescriptOptions = Schema.decodeUnknownEffect(Schema.UndefinedOr(Schema.Struct(Struct.Record(['compiler', 'oxlintConfig', 'stylelintConfig'], Schema.optionalKey(Schema.String)))));

const hashedPackages = (targets: readonly TargetConfiguration[]) => new Set(targets.flatMap(({ inputs = [] }) => inputs.flatMap((input) => (Predicate.isString(input) || !('externalDependencies' in input) ? [] : input.externalDependencies))));
const scripts = (held: unknown): string[] => (Predicate.isObjectOrArray(held) ? [...(Array.isArray(held) && held[0] === 'node' ? held.filter(Predicate.isString).filter((word) => SCRIPT.test(word)) : []), ...Record.values<string, unknown>({ ...held }).flatMap(scripts)] : []);

const mergeWorkspace = (left: WorkspaceProjectConfig, right: WorkspaceProjectConfig): WorkspaceProjectConfig => {
    const concat = <A>(first: A | readonly A[] | undefined, second: A | readonly A[] | undefined): A[] | undefined => (first === undefined && second === undefined ? undefined : [...Array.ensure(first ?? []), ...Array.ensure(second ?? [])]);
    return { ...left, ...right, entry: concat(left.entry, right.entry), ignoreDependencies: concat(left.ignoreDependencies, right.ignoreDependencies), project: concat(left.project, right.project) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const configuration = Effect.gen(function* () {
    // --- [DISCOVERY]

    const fs = yield* FileSystem.FileSystem;
    const workspaceRoot = dirname(import.meta.dirname);
    const [packageFile, pnpmWorkspaceFile] = NxWorkspace.MANIFESTS;
    const suffixes = { chromeManifests: Manifest.file, claudeManifests: Mod.manifest, generators: Generator.file, hostingConfigs: 'hosting.config.ts', packageDeclarations: 'package.d.json.ts', packageManifests: packageFile, tsconfigs: 'tsconfig.json', vitestConfigs: 'vitest.config.ts' };
    const [nxConfig, { pnpmfile }, paths] = yield* Effect.all(
        [
            Effect.sync(() => readNxJsonFromDisk(workspaceRoot)),
            fs.readFileString(join(workspaceRoot, pnpmWorkspaceFile)).pipe(
                Effect.flatMap((text) => Effect.fromResult(Yaml.parse(text))),
                Effect.flatMap(decodePnpmWorkspace),
            ),
            Effect.promise(() =>
                globWithWorkspaceContext(
                    workspaceRoot,
                    Record.values(suffixes).map((suffix) => `**/${suffix}`),
                ),
            ),
        ],
        { concurrency: 'unbounded' },
    );
    const { chromeManifests, claudeManifests, generators, hostingConfigs, packageDeclarations, packageManifests, tsconfigs, vitestConfigs } = Record.map(suffixes, (suffix) => paths.filter((file) => file === suffix || file.endsWith(`/${suffix}`)));
    const workspaces = new Map(packageManifests.map(dirname).map((root) => [root, root]));
    const tsconfigRoots = new Set(tsconfigs.map(dirname));
    const workspaceOf = (root: string) => findProjectForPath(root, workspaces) ?? '.';
    const { compiler, oxlintConfig, stylelintConfig } = (yield* decodeTypescriptOptions(Array.findFirst(nxConfig.plugins ?? [], (plugin) => (Predicate.isObject(plugin) && plugin.plugin === '@rasm/nx-typescript' ? Option.fromUndefinedOr(plugin.options) : Option.none())).pipe(Option.getOrUndefined))) ?? {};

    // --- [SOURCES]

    const claudeEntries = yield* Effect.forEach(
        claudeManifests.map((manifest) => join(manifest, relative(Mod.manifest, '.'))).filter((root) => workspaces.has(root)),
        (root) =>
            Effect.gen(function* () {
                const directory = join(workspaceRoot, root);
                const modules = yield* claudeCodePlugin.modules(directory).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Record.empty<string, string>())));
                const files = yield* claudeCodePlugin.files(directory);
                return [
                    root,
                    {
                        entry: Record.values(modules)
                            .map((module) => NxWorkspace.relativize(directory, module))
                            .concat(files),
                    },
                ] as const;
            }),
        { concurrency: 'unbounded' },
    );
    const chromeEntries = yield* Effect.filterMapEffect(
        chromeManifests,
        (file) => {
            const root = dirname(file);
            const owner = workspaceOf(root);
            return chromeExtension.entries(join(workspaceRoot, root)).pipe(Effect.map((sources) => Result.fromOption(sources, Function.constVoid).pipe(Result.map((found) => [owner, { entry: found.map((source) => NxWorkspace.relativize(join(workspaceRoot, owner), source)) }] as const))));
        },
        { concurrency: 'unbounded' },
    );
    const hostingEntries = hostingConfigs
        .map(dirname)
        .filter((root) => workspaces.has(root))
        .map((root) => [root, { entry: 'server/main.ts' }] as const);
    const moduleEntries = [...generators, ...packageDeclarations].map((file) => [dirname(file), { entry: basename(file) }] as const);
    const benchmarkProjects = (yield* Effect.filter(workspaces.keys(), (root) => fs.exists(join(workspaceRoot, root, 'fixtures')), { concurrency: 'unbounded' })).map((root): readonly [string, WorkspaceProjectConfig] => [root, { project: ['**/*!', '!fixtures/**'] }]);

    // --- [DEPENDENCIES]

    const graph = yield* Effect.try({ try: () => readCachedProjectGraph(), catch: (cause) => new Cause.UnknownError(cause, 'knip reads the project graph Nx caches when it runs this target') });
    const projects = Record.values(graph.nodes);
    const scriptEntries = projects.flatMap(({ data }) => {
        const entry = scripts(Record.values(data.targets ?? {}).map(({ options }): unknown => options));
        return workspaces.has(data.root) && Array.isReadonlyArrayNonEmpty(entry) ? [[data.root, { entry }] as const] : [];
    });
    const importedPackages = (files: readonly string[]) =>
        Effect.forEach(files, (file) => NxWorkspace.read(resolve(workspaceRoot, file)), { concurrency: 'unbounded' }).pipe(
            Effect.map((texts) => new Set(Array.getSomes(texts).flatMap((text) => ts.preProcessFile(text).importedFiles.flatMap(({ fileName }) => Array.fromNullishOr(PACKAGE.exec(fileName)?.groups?.['name']))))),
        );
    const sources = Array.groupBy(yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, ['**/*.{ts,tsx,mts,cts}'])), workspaceOf);
    const dependencyIgnores = yield* Effect.filterMapEffect(
        Record.toEntries(Array.groupBy(projects, ({ data }) => workspaceOf(data.root))),
        ([workspace, nodes]) => {
            const [compiled, plain] = Array.partition(nodes, (node) => (tsconfigRoots.has(node.data.root) ? Result.succeed(node) : Result.fail(node)));
            const consumed = hashedPackages(plain.flatMap(({ data }) => Record.values(data.targets ?? {})));
            const generating = hashedPackages(compiled.flatMap(({ data }) => (generators.includes(join(data.root, Generator.file)) ? Array.fromNullishOr(data.targets?.['codegen']) : [])));
            const written = compiled.flatMap((node) => Record.keys(node.data.targets ?? {}).flatMap((target) => getOutputsForTargetAndConfiguration({ project: node.name, target }, {}, node))).filter((file) => !NxWorkspace.isContained(relative(workspace, file)));
            const records = compiled.flatMap(({ data }) => Record.values(data.targets ?? {}).flatMap(({ options }) => Option.toArray(decodeEmitted(options))));
            const emitted = Effect.forEach(records, ({ emitted: record }) => NxWorkspace.decodeOptionalFile(Emitted, record, { root: workspaceRoot }), { concurrency: 'unbounded' });
            return Effect.all({
                named: Effect.flatMap(emitted, (files) => importedPackages([...Array.getSomes(files).flatMap(Record.values).flatMap(Record.keys), ...written].filter((file) => DECLARATION.test(file)))),
                imported: importedPackages(sources[workspace] ?? []),
                manifest: fs.readFileString(join(workspaceRoot, workspace, packageFile)).pipe(Effect.flatMap(decodePackageManifest)),
            }).pipe(
                Effect.map(({ named, imported, manifest }) => {
                    const [published = [], tools = [], peers = []] = (['dependencies', 'devDependencies', 'peerDependencies'] as const).map((section) => WorkspaceDependencies.names(manifest, [section]));
                    const read = named
                        .union(consumed)
                        .intersection(new Set([...published, ...tools]))
                        .union(generating.intersection(new Set(tools.filter((name) => !name.startsWith('@types/')))));
                    return Result.liftPredicate([...read.difference(imported).difference(new Set([...peers, ...BUILTIN_IGNORED]))], Array.isArrayNonEmpty, Function.constVoid).pipe(Result.map((ignoreDependencies) => [workspace, { ignoreDependencies }] as const));
                }),
            );
        },
        { concurrency: 'unbounded' },
    );

    // --- [CONFIGURATION]

    return {
        cycles: { dynamicImports: true },
        include: ['binaries', 'catalogReferences', 'cycles', 'dependencies', 'duplicates', 'enumMembers', 'exports', 'files', 'namespaceMembers', 'subpaths', 'types', 'unlisted', 'unresolved'],
        rules: { cycles: 'error' },
        treatConfigHintsAsErrors: true,
        treatTagHintsAsErrors: true,

        ignoreBinaries: ['lsappinfo', 'nix-instantiate', 'osacompile', 'uv', 'xcode-select'],
        ignoreDependencies: ['@effect/language-service', 'adobe', Mod.module],
        ignoreIssues: { 'products/apps/chrome/{mezrab,varaq}/package.json': ['subpaths'] },

        compilers: {
            css: (text: string) =>
                [...text.replaceAll(/\/\*[\s\S]*?\*\//gv, '').matchAll(/@import\s+(?:url\(\s*)?(?:["'](?<imported>[^"']+)["']|(?<bare>[^\s"'\)]+))\s*\)?|url\(\s*["']?(?<asset>(?:@[^\s"'\)\/]+\/|(?!data:|https?:|[#.\/])[^\s"'\).\/:]+\/)[^\s"'\)]+)["']?\s*\)/gv)]
                    .flatMap(({ groups }) => Array.fromNullishOr(groups?.['imported'] ?? groups?.['bare'] ?? groups?.['asset']))
                    .map((specifier) => `import ${Formatter.formatJson(specifier)};`)
                    .join('\n'),
        },

        oxlint: { config: Array.fromNullishOr(oxlintConfig) },
        ...(pnpmfile !== undefined && { pnpm: { entry: [pnpmfile] } }),
        stylelint: { config: Array.fromNullishOr(stylelintConfig) },
        wrangler: { entry: ['cloudflare.config.ts', '**/*.worker.ts', '**/*.entry.ts'] },

        workspaces: Record.union(
            {
                '.': { entry: vitestConfigs.filter((file) => !workspaces.has(dirname(file))), ignoreDependencies: ['@rasm/extendscript', 'dprint', 'dprint-plugin-malva', 'dprint-plugin-markup', 'oxfmt', ...Array.fromNullishOr(compiler), ...(nxConfig.conformance === undefined ? [] : ['@nx/conformance'])], project: [] },
                'products/apps/adobe/atelier/server': { ignoreDependencies: ['es5-shim'] },
                'tests/support/typescript/bench': { entry: ['browser-provider.ts', 'provider.config.ts'] },
            },
            Record.map(
                Array.groupBy([...claudeEntries, ...chromeEntries, ...hostingEntries, ...scriptEntries, ...dependencyIgnores, ...benchmarkProjects, ...moduleEntries], ([root]) => root),
                (rows) => Array.reduce(rows, {}, (workspace: WorkspaceProjectConfig, [, derived]) => mergeWorkspace(workspace, derived)),
            ),
            mergeWorkspace,
        ),
    } satisfies KnipConfiguration;
}).pipe(Effect.provide(layer));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

export default defineConfig(() => Effect.runPromise(configuration));
