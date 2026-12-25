import { basename, dirname, join, matchesGlob, relative, resolve } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { readCachedProjectGraph, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, globWithWorkspaceContext, readNxJsonFromDisk } from '@nx/devkit/internal';
import { ModLayout } from '@rasm/claude-mods/plugin/layout';
import { modVite } from '@rasm/claude-mods/plugin/vite.node';
import { Generator } from '@rasm/nx/generator';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ExtensionManifest } from '@rasm/web-extension/manifest';
import { extensionVite } from '@rasm/web-extension/vite.node';
import { Array, Cause, Effect, FileSystem, Formatter, Function, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import type { KnipConfiguration, WorkspaceProjectConfig } from 'knip';
import { defineConfig } from 'knip/config';
import ts from 'typescript';

// --- [VALUES] --------------------------------------------------------------------------

const BUILTIN_IGNORED = new Set(['@types/node', 'knip', 'nx', 'typescript']);
const PACKAGE = /^(?!node:)(?<name>(?:@[^\/]+\/)?[^#.\/][^\/]*)/v;
const SCRIPT = /\.[cm]?ts$/v;
const DECLARATION = /\.d(?:\.json)?\.ts$/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePackageManifest = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ ...NxWorkspace.dependencyFields, imports: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) })));
const decodePublished = Schema.decodeUnknownOption(Schema.Struct({ outDir: Schema.String, emitDeclarationOnly: Schema.optionalKey(Schema.Literal(false)) }));
const decodeTypescriptOptions = Schema.decodeUnknownEffect(Schema.UndefinedOr(Schema.Struct(Struct.Record(['compiler', 'oxlintConfig', 'stylelintConfig'], Schema.optionalKey(Schema.String)))));

const hashedDependencies = (targets: readonly TargetConfiguration[]) => new Set(targets.flatMap(({ inputs = [] }) => inputs.flatMap((input) => (Predicate.isString(input) || !('externalDependencies' in input) ? [] : input.externalDependencies))));
const scriptPaths = (value: unknown): string[] => (Predicate.isObjectOrArray(value) ? [...(Array.isArray(value) && value[0] === 'node' ? value.filter(Predicate.isString).filter((word) => SCRIPT.test(word)) : []), ...Record.values<string, unknown>({ ...value }).flatMap(scriptPaths)] : []);

const mergeWorkspace = (left: WorkspaceProjectConfig, right: WorkspaceProjectConfig): WorkspaceProjectConfig => {
    const concat = <A>(first: A | readonly A[] | undefined, second: A | readonly A[] | undefined): A[] | undefined => (first === undefined && second === undefined ? undefined : [...Array.ensure(first ?? []), ...Array.ensure(second ?? [])]);
    return { ...left, ...right, entry: concat(left.entry, right.entry), ignoreDependencies: concat(left.ignoreDependencies, right.ignoreDependencies), project: concat(left.project, right.project) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const configuration = Effect.gen(function* () {
    // --- [DISCOVERY]

    const fs = yield* FileSystem.FileSystem;
    const workspaceRoot = dirname(import.meta.dirname);
    const [packageFile] = NxWorkspace.MANIFESTS;
    const suffixes = { chromeManifests: ExtensionManifest.file, claudeManifests: ModLayout.manifest, generators: Generator.file, hostingConfigs: 'hosting.config.ts', packageManifests: packageFile, vitestConfigs: 'vitest.config.ts' };
    const [nxConfig, paths] = yield* Effect.all(
        [
            Effect.sync(() => readNxJsonFromDisk(workspaceRoot)),
            Effect.promise(() =>
                globWithWorkspaceContext(
                    workspaceRoot,
                    Record.values(suffixes).map((suffix) => `**/${suffix}`),
                ),
            ),
        ],
        { concurrency: 'unbounded' },
    );
    const { chromeManifests, claudeManifests, generators, hostingConfigs, packageManifests, vitestConfigs } = Record.map(suffixes, (suffix) => paths.filter((file) => file === suffix || file.endsWith(`/${suffix}`)));
    const workspaces = new Map(packageManifests.map(dirname).map((root) => [root, root]));
    const workspaceOf = (root: string) => findProjectForPath(root, workspaces) ?? '.';
    const { compiler, oxlintConfig, stylelintConfig } = (yield* decodeTypescriptOptions(Array.findFirst(nxConfig.plugins ?? [], (plugin) => (Predicate.isObject(plugin) && plugin.plugin === '@rasm/nx-typescript' ? Option.fromUndefinedOr(plugin.options) : Option.none())).pipe(Option.getOrUndefined))) ?? {};

    // --- [SOURCES]

    const claudeEntries = yield* Effect.forEach(
        claudeManifests,
        Effect.fnUntraced(function* (manifest) {
            const directory = join(workspaceRoot, manifest, relative(ModLayout.manifest, '.'));
            const owner = workspaceOf(NxWorkspace.relativize(workspaceRoot, directory));
            const modules = yield* modVite.entry(directory).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Record.empty<string, string>())));
            const files = yield* modVite.files(directory);
            const entry = [...Record.values(modules), ...files.map((file) => join(directory, file))].map((source) => NxWorkspace.relativize(join(workspaceRoot, owner), source));
            return [owner, { entry }] as const;
        }),
        { concurrency: 'unbounded' },
    );
    const chromeEntries = yield* Effect.filterMapEffect(
        chromeManifests,
        (file) => {
            const owner = workspaceOf(dirname(file));
            return Effect.map(extensionVite.entries(join(workspaceRoot, dirname(file))), (sources) =>
                Result.fromOption(sources, Function.constVoid).pipe(Result.map((found): readonly [string, WorkspaceProjectConfig] => [owner, { entry: found.map((source) => NxWorkspace.relativize(join(workspaceRoot, owner), source)) }])),
            );
        },
        { concurrency: 'unbounded' },
    );
    const hostingEntries = hostingConfigs
        .map(dirname)
        .filter((root) => workspaces.has(root))
        .map((root) => [root, { entry: 'server/main.ts' }] as const);
    const moduleEntries = generators.map((file) => [dirname(file), { entry: basename(file) }] as const);

    // --- [DEPENDENCIES]

    const graph = yield* Effect.try({ try: () => readCachedProjectGraph(), catch: (cause) => new Cause.UnknownError(cause, 'knip reads the project graph Nx caches when it runs this target') });
    const projects = Record.values(graph.nodes);
    const scriptEntries = projects.flatMap(({ data }) => {
        const entry = scriptPaths(Record.values(data.targets ?? {}).map(({ options }): unknown => options));
        return workspaces.has(data.root) && Array.isReadonlyArrayNonEmpty(entry) ? [[data.root, { entry }] as const] : [];
    });
    const importedPackages = (files: readonly string[]) =>
        Effect.forEach(files, (file) => NxWorkspace.read(resolve(workspaceRoot, file)), { concurrency: 'unbounded' }).pipe(
            Effect.map((texts) => new Set(Array.getSomes(texts).flatMap((text) => ts.preProcessFile(text).importedFiles.flatMap(({ fileName }) => Array.fromNullishOr(PACKAGE.exec(fileName)?.groups?.['name']))))),
        );
    const sources = Array.groupBy(yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, ['**/*.{ts,tsx,mts,cts}'])), workspaceOf);
    const declarationEntries = Record.keys(Record.filter(sources, (files) => files.some((file) => DECLARATION.test(file)))).map((root) => [root, { entry: '**/*.d.{ts,json.ts}' }] as const);
    const generatorEntries = projects.flatMap(({ data }) => {
        const folders = (data.targets?.['codegen']?.inputs ?? []).filter(Predicate.isString).map((input) => input.replace('{workspaceRoot}/', ''));
        const entry = folders.filter((folder) => folder.endsWith('/**/*') && sources[data.root]?.some((file) => matchesGlob(file, folder)) === true).map((folder) => `${NxWorkspace.relativize(data.root, folder)}.ts`);
        return Array.isReadonlyArrayNonEmpty(entry) ? [[data.root, { entry }] as const] : [];
    });
    const manifests = Record.fromEntries(
        yield* Effect.forEach(
            packageManifests,
            (file) =>
                fs.readFileString(join(workspaceRoot, file)).pipe(
                    Effect.flatMap(decodePackageManifest),
                    Effect.map((manifest) => [dirname(file), manifest] as const),
                ),
            { concurrency: 'unbounded' },
        ),
    );
    const dependencyIgnores = yield* Effect.filterMapEffect(
        Record.toEntries(Array.groupBy(projects, ({ data }) => workspaceOf(data.root))),
        ([workspace, nodes]) => {
            const [typescriptProjects, otherProjects] = Array.partition(nodes, (node) => (node.data.metadata?.technologies?.includes('typescript') === true ? Result.succeed(node) : Result.fail(node)));
            const toolPackages = hashedDependencies(otherProjects.flatMap(({ data }) => Record.values(data.targets ?? {}))).union(new Set(workspace === '.' ? Array.fromNullishOr(compiler) : []));
            const codegenPackages = hashedDependencies(typescriptProjects.flatMap(({ data }) => (generators.includes(join(data.root, Generator.file)) ? Array.fromNullishOr(data.targets?.['codegen']) : [])));
            const outDirs = typescriptProjects.flatMap(({ data }) => Record.values(data.targets ?? {}).flatMap(({ options }) => Option.toArray(decodePublished(options)).map(({ outDir }) => join(workspaceRoot, outDir))));
            const [published = [], tools = [], peers = []] = (['dependencies', 'devDependencies', 'peerDependencies'] as const).map((section) => Record.keys(manifests[workspace]?.[section] ?? {}));
            return Effect.all({
                declarationImports: Effect.flatMap(
                    Effect.forEach(outDirs, (folder) => fs.glob('**/*.d.ts', { root: folder }).pipe(Effect.map(Array.map((file) => join(folder, file))))),
                    (declarations) => importedPackages(declarations.flat()),
                ),
                sourceImports: importedPackages(sources[workspace] ?? []),
            }).pipe(
                Effect.map(({ declarationImports, sourceImports }) => {
                    const read = declarationImports
                        .union(toolPackages)
                        .intersection(new Set([...published, ...tools]))
                        .union(codegenPackages.intersection(new Set(tools.filter((name) => !name.startsWith('@types/')))));
                    return Result.liftPredicate([...read.difference(sourceImports).difference(new Set([...peers, ...BUILTIN_IGNORED]))], Array.isArrayNonEmpty, Function.constVoid).pipe(Result.map((ignoreDependencies) => [workspace, { ignoreDependencies }] as const));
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

        ignoreBinaries: ['lsappinfo', 'osacompile', 'uv', 'xcode-select'],
        ignoreDependencies: ['@effect/language-service', 'adobe', 'uxp', ModLayout.module],
        ignoreIssues: Record.fromIterableWith(Record.keys(Record.filter(manifests, ({ imports = {} }) => Record.keys(imports).some((row) => row.includes('?')))), (root) => [join(root, packageFile), ['subpaths' as const]]),

        compilers: {
            css: (text: string) =>
                [...text.replaceAll(/\/\*[\s\S]*?\*\//gv, '').matchAll(/@import\s+(?:url\(\s*)?(?:["'](?<imported>[^"']+)["']|(?<bare>[^\s"'\)]+))\s*\)?|url\(\s*["']?(?<asset>(?:@[^\s"'\)\/]+\/|(?!data:|https?:|[#.\/])[^\s"'\).\/:]+\/)[^\s"'\)]+)["']?\s*\)/gv)]
                    .flatMap(({ groups }) => Array.fromNullishOr(groups?.['imported'] ?? groups?.['bare'] ?? groups?.['asset']))
                    .map((specifier) => `import ${Formatter.formatJson(specifier)};`)
                    .join('\n'),
        },

        oxlint: { config: Array.fromNullishOr(oxlintConfig) },
        stylelint: { config: Array.fromNullishOr(stylelintConfig) },
        wrangler: { entry: ['**/cloudflare.config.ts', '**/*.worker.ts', '**/*.entry.ts'] },

        workspaces: Record.union(
            {
                '.': {
                    entry: vitestConfigs.filter((file) => !workspaces.has(dirname(file))),
                    ignoreDependencies: ['@adobe-uxp-types/uxp', '@rasm/extendscript', 'dprint', 'dprint-plugin-malva', 'dprint-plugin-markup', 'oxfmt', ...(nxConfig.conformance === undefined ? [] : ['@nx/conformance'])],
                    nx: { config: ['nx.json', ...Array.fromNullishOr(nxConfig.extends), packageFile] },
                    project: [],
                },
            },
            Record.map(
                Array.groupBy([...claudeEntries, ...chromeEntries, ...hostingEntries, ...scriptEntries, ...generatorEntries, ...declarationEntries, ...dependencyIgnores, ...moduleEntries], ([root]) => root),
                (rows) => Array.reduce(rows, {}, (workspace: WorkspaceProjectConfig, [, additions]) => mergeWorkspace(workspace, additions)),
            ),
            mergeWorkspace,
        ),
    } satisfies KnipConfiguration;
}).pipe(Effect.provide(layer));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

export default defineConfig(() => Effect.runPromise(configuration));
