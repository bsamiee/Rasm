import { dirname, join, relative, resolve } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { readCachedProjectGraph, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, readNxJsonFromDisk } from '@nx/devkit/internal';
import { PluginLayout } from '@rasm/claude-mods/plugin/layout';
import { modVite } from '@rasm/claude-mods/plugin/vite.node';
import { CodegenModule } from '@rasm/nx/codegen-module';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ExtensionManifest } from '@rasm/web-extension/manifest';
import { extensionVite } from '@rasm/web-extension/vite.node';
import { Array, Cause, Effect, FileSystem, Filter, Formatter, Function, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import type { KnipConfiguration } from 'knip';
import { defineConfig } from 'knip/config';
import { matchGlobPaths } from 'nx/src/native';
import { getPackageNameFromImportPath } from 'nx/src/utils/get-package-name-from-import-path';
import { multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import ts from 'typescript';

// --- [VALUES] --------------------------------------------------------------------------

const BUILTIN_IGNORED = new Set(['@types/node', 'knip', 'nx', 'typescript']);
const PACKAGE = /^(?!node:)[^#.\/]/v;
const SCRIPT = /\.[cm]?ts$/v;
const DECLARATIONS = '**/*.d.{ts,mts,cts,*.ts}';

// --- [OPERATIONS] ----------------------------------------------------------------------

const PackageManifest = Schema.fromJsonString(Schema.Struct({ ...NxWorkspace.dependencyFields, exports: Schema.optionalKey(Schema.Unknown), imports: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) }));
const decodePublished = Schema.decodeUnknownOption(Schema.Struct({ compiler: Schema.String, outDir: Schema.String, emitDeclarationOnly: Schema.optionalKey(Schema.Literal(false)) }));
const decodeTypescriptOptions = Schema.decodeUnknownEffect(Schema.UndefinedOr(Schema.Struct(Struct.Record(['compiler', 'oxlintConfig', 'stylelintConfig'], Schema.optionalKey(Schema.String)))));

const hashedDependencies = (targets: readonly TargetConfiguration[]) => new Set(targets.flatMap(({ inputs = [] }) => inputs.flatMap((input) => (Predicate.isString(input) || !('externalDependencies' in input) ? [] : input.externalDependencies))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const configuration = Effect.gen(function* () {
    // --- [DISCOVERY]

    const fs = yield* FileSystem.FileSystem;
    const workspaceRoot = dirname(import.meta.dirname);
    const [packageFile] = NxWorkspace.MANIFESTS;
    const nxConfig = readNxJsonFromDisk(workspaceRoot);
    const [chromeManifests = [], claudeManifests = [], generators = [], packageManifests = [], vitestConfigs = [], sourceFiles = [], declarations = []] = yield* Effect.promise(() =>
        multiGlobWithWorkspaceContext(workspaceRoot, [`**/${ExtensionManifest.file}`, `**/${PluginLayout.manifest}`, `**/${CodegenModule.file}`, `**/${packageFile}`, '**/vitest.config.ts', '**/*.{ts,tsx,mts,cts}', DECLARATIONS]),
    );
    const workspaces = new Map(packageManifests.map(dirname).map((root) => [root, root]));
    const workspaceOf = (root: string) => findProjectForPath(root, workspaces) ?? '.';
    const { compiler, oxlintConfig, stylelintConfig } = (yield* decodeTypescriptOptions(Array.findFirst(nxConfig.plugins ?? [], (plugin) => (Predicate.isObject(plugin) && plugin.plugin === '@rasm/nx-typescript' ? Option.fromUndefinedOr(plugin.options) : Option.none())).pipe(Option.getOrUndefined))) ?? {};

    // --- [SOURCES]

    const claudeEntries = yield* Effect.forEach(
        claudeManifests,
        Effect.fnUntraced(function* (manifest) {
            const directory = join(manifest, relative(PluginLayout.manifest, '.'));
            const entries = yield* modVite.readEntries(join(workspaceRoot, directory));
            return entries.map((source) => join(directory, source));
        }),
        { concurrency: 'unbounded' },
    );
    const chromeEntries = yield* Effect.forEach(chromeManifests, (file) => Effect.map(extensionVite.entries(join(workspaceRoot, dirname(file))), (sources) => Option.getOrElse(sources, Array.empty<string>).map((source) => NxWorkspace.relativize(workspaceRoot, source))), { concurrency: 'unbounded' });

    // --- [DEPENDENCIES]

    const graph = yield* Effect.try({ try: () => readCachedProjectGraph(), catch: (cause) => new Cause.UnknownError(cause, 'knip reads the project graph Nx caches when it runs this target') });
    const projects = Record.values(graph.nodes);
    const scriptPaths = (value: unknown, directory = workspaceRoot): string[] => {
        const cwd = Predicate.isObject(value) && Predicate.isString(value['cwd']) ? resolve(workspaceRoot, value['cwd']) : directory;
        const argv = Array.isArray(value) ? value : [];
        const parts = Predicate.isObject(value) ? Record.values(value) : argv;
        const [binary, first] = argv;
        return binary === 'node' ? (Predicate.isString(first) && !first.startsWith('-') ? [first] : argv).filter((word): word is string => Predicate.isString(word) && SCRIPT.test(word)).map((word) => NxWorkspace.relativize(workspaceRoot, resolve(cwd, word))) : parts.flatMap((part) => scriptPaths(part, cwd));
    };
    const scripts = projects.flatMap(({ data }) => Record.values(data.targets ?? {}).flatMap(({ options }) => scriptPaths(options)));
    const importedPackages = (files: readonly string[]) =>
        Effect.forEach(files, (file) => NxWorkspace.readOptional(resolve(workspaceRoot, file)), { concurrency: 'unbounded' }).pipe(Effect.map((texts) => new Set(Array.getSomes(texts).flatMap((text) => ts.preProcessFile(text).importedFiles.map(({ fileName }) => getPackageNameFromImportPath(fileName))))));
    const sources = Array.groupBy(sourceFiles, workspaceOf);
    const generatorEntries = projects.flatMap(({ data }) => {
        const folders = (data.targets?.['codegen']?.inputs ?? []).filter(Predicate.isString).map((input) => input.replace('{workspaceRoot}/', ''));
        return folders.filter((folder) => folder.endsWith('/**/*') && matchGlobPaths([folder], sources[data.root] ?? []).includes(true)).map((folder) => `${folder}.ts`);
    });
    const manifests = Record.fromEntries(yield* Effect.forEach(packageManifests, (file) => Effect.map(NxWorkspace.decodeFile(PackageManifest, file, { root: workspaceRoot }), (manifest) => [dirname(file), manifest] as const), { concurrency: 'unbounded' }));
    const dependencyIgnores = yield* Effect.filterMapEffect(
        Record.toEntries(Array.groupBy(projects, ({ data }) => workspaceOf(data.root))),
        Effect.fnUntraced(function* ([workspace, nodes]) {
            const [typescriptProjects, otherProjects] = Array.partition(
                nodes,
                Filter.fromPredicate(({ data }) => data.metadata?.technologies?.includes('typescript') === true),
            );
            const toolPackages = hashedDependencies(otherProjects.flatMap(({ data }) => Record.values(data.targets ?? {}))).union(new Set(workspace === '.' ? Array.fromNullishOr(compiler) : []));
            const commands = typescriptProjects.flatMap(({ data }) => Array.fromNullishOr(data.targets?.['codegen'])).filter(({ metadata }) => metadata?.['binaries'] !== undefined);
            const outDirs = typescriptProjects.flatMap(({ data }) => Record.values(data.targets ?? {}).flatMap(({ options }) => Option.toArray(decodePublished(options)).map(({ outDir }) => join(workspaceRoot, outDir))));
            const [published = [], tools = [], peers = []] = (['dependencies', 'devDependencies', 'peerDependencies'] as const).map((section) => Record.keys(manifests[workspace]?.[section] ?? {}));
            const eligible = new Set([...published, ...tools]).difference(new Set([...peers, ...BUILTIN_IGNORED]));
            const files = yield* Effect.forEach(eligible.size === 0 ? [] : outDirs, (folder) => fs.glob(DECLARATIONS, { root: folder }).pipe(Effect.map(Array.map((file) => join(folder, file)))));
            const generated = hashedDependencies(commands).intersection(new Set(tools.filter((name) => !name.startsWith('@types/'))));
            const candidates = (yield* importedPackages(files.flat())).union(toolPackages).union(generated).intersection(eligible);
            const imported = yield* importedPackages(candidates.size === 0 ? [] : (sources[workspace] ?? []));
            return Result.liftPredicate([...candidates.difference(imported)], Array.isArrayNonEmpty, Function.constVoid).pipe(Result.map((ignoreDependencies) => [workspace, { ignoreDependencies }] as const));
        }),
        { concurrency: 'unbounded' },
    );

    // --- [CONFIGURATION]

    const exportable = [...chromeEntries.flat(), ...declarations];
    const exported = matchGlobPaths(
        Record.toEntries(manifests).flatMap(([root, manifest]) => NxWorkspace.exportTargets(manifest.exports).map((file) => join(root, file))),
        exportable,
    );
    const { '.': rootFiles = [], ...entries } = Array.groupBy([...claudeEntries.flat(), ...generators, ...scripts, ...exportable.filter((_, index) => exported[index] !== true), ...generatorEntries], workspaceOf);
    const { '.': rootTools, ...dependencies } = Record.fromEntries(dependencyIgnores);
    return {
        cycles: { dynamicImports: true },
        include: ['binaries', 'catalogReferences', 'cycles', 'dependencies', 'duplicates', 'enumMembers', 'exports', 'files', 'namespaceMembers', 'subpaths', 'types', 'unlisted', 'unresolved'],
        rules: { cycles: 'error' },
        treatConfigHintsAsErrors: true,
        treatTagHintsAsErrors: true,

        ignoreBinaries: ['lsappinfo', 'osacompile', 'uv', 'xcode-select'],
        ignoreDependencies: ['@effect/language-service', 'adobe', 'uxp', PluginLayout.module],
        ignoreIssues: Record.fromIterableWith(Record.keys(Record.filter(manifests, ({ imports = {} }) => Record.toEntries(imports).some(([row, target]) => row.includes('?') || (Predicate.isString(target) && PACKAGE.test(target))))), (root) => [join(root, packageFile), ['subpaths' as const]]),

        compilers: {
            css: (text: string) =>
                [...text.replaceAll(/\/\*[\s\S]*?\*\//gv, '').matchAll(/@import\s+(?:url\(\s*)?(?:["'](?<imported>[^"']+)["']|(?<bare>[^\s"'\)]+))\s*\)?|url\(\s*["']?(?<asset>(?:@[^\s"'\)\/]+\/|(?!data:|https?:|[#.\/])[^\s"'\).\/:]+\/)[^\s"'\)]+)["']?\s*\)/gv)]
                    .flatMap(({ groups }) => Array.fromNullishOr(groups?.['imported'] ?? groups?.['bare'] ?? groups?.['asset']))
                    .map((specifier) => `import ${Formatter.formatJson(specifier)};`)
                    .join('\n'),
        },

        oxlint: { config: Array.fromNullishOr(oxlintConfig) },
        stylelint: { config: Array.fromNullishOr(stylelintConfig) },
        wrangler: { entry: ['**/cloudflare.config.ts', '**/*.{worker,workerd}.ts', '**/*.entry.ts'] },

        workspaces: {
            '.': {
                entry: Array.dedupe([...rootFiles, ...vitestConfigs.filter((file) => !workspaces.has(dirname(file)))]),
                ignoreDependencies: ['@adobe-uxp-types/uxp', '@rasm/extendscript', 'dprint', 'dprint-plugin-malva', 'dprint-plugin-markup', 'oxfmt', ...(nxConfig.conformance === undefined ? [] : ['@nx/conformance']), ...(rootTools?.ignoreDependencies ?? [])],
                nx: { config: ['nx.json', ...Array.fromNullishOr(nxConfig.extends), packageFile] },
                project: [],
            },
            ...dependencies,
            ...Record.map(entries, (files, root) => ({ ...dependencies[root], entry: Array.dedupe(files.map((file) => NxWorkspace.relativize(root, file))) })),
        },
    } satisfies KnipConfiguration;
}).pipe(Effect.provide(layer));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

export default defineConfig(() => Effect.runPromise(configuration));
