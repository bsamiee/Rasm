import { existsSync } from 'node:fs';
import { createRequire, findPackageJSON } from 'node:module';
import { basename, dirname, extname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import type { loadConfig } from '@cloudflare/config';
import { DependencyType, detectPackageManager, type RawProjectGraphDependency, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, getCatalogManager, getLockFileName, globWithWorkspaceContext, hashFile, isRelativePath, type PackageJson } from '@nx/devkit/internal';
import { infer, type Workspace } from '@rasm/nx/inference';
import { spawn } from '@rasm/nx/runtime';
import type { API, ParsedCommandLine } from '@typescript/native/sync';
import { Array, Cause, Effect, FileSystem, Option, Predicate, Record, Result, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';
import npa from 'npm-package-arg';
import { getRootTsConfigFileName } from 'nx/src/plugins/js/utils/typescript';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';

// --- [TYPES] ---------------------------------------------------------------------------

type Program = Omit<ReturnType<typeof resolveProgram>, 'extended'> & Readonly<Record<'installed' | 'ignored', readonly string[]>>;
interface Entry {
    readonly file: string;
    readonly parsed: ParsedCommandLine;
    readonly chain: readonly string[];
    readonly loaded: readonly string[];
    readonly buildInfo: readonly string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'package.json';
const MANAGERS = {
    npm: { pack: ['pack'], to: ['--pack-destination'], lock: ['install', 'dedupe'], prune: ['cache', 'verify'] },
    pnpm: { pack: ['pack'], to: ['--out', '%s.tgz'], lock: ['dedupe'], prune: ['store', 'prune'] },
    yarn: { pack: ['pack'], to: ['--out', '%s.tgz'], lock: ['install', 'dedupe'], prune: ['cache', 'clean'] },
    bun: { pack: ['pm', 'pack'], to: ['--destination'], lock: ['install', 'dedupe'], prune: ['pm', 'cache', 'rm'] },
} as const;
const TSCONFIG = 'tsconfig.json';
const SCRIPTS = '**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    compiler: Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed('typescript'))),
    patches: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    knipConfig: Schema.optionalKey(Schema.String),
    supported: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});
const PackageExports = Schema.fromJsonString(Schema.Struct({ exports: Schema.Struct({ '.': Schema.Struct({ import: Schema.String }) }) }));
const KnipPlugins = Schema.Struct({
    Plugins: Schema.Record(Schema.String, Schema.Struct({ config: Schema.Union([Schema.Array(Schema.String), Schema.declare(Predicate.isFunction)]).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))), isRootOnly: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))) })),
});
const JscpdOptions = Schema.fromJsonString(Schema.Struct({ pattern: Schema.NullOr(Schema.String), ignore: Schema.Array(Schema.String) }));
const TsconfigJson = Schema.Struct({ extends: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])), files: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey), include: Schema.String.pipe(Schema.Array, Schema.optionalKey) });
const JsPlugins = Schema.Struct({ jsPlugins: Schema.Union([Schema.String, Schema.Struct({ specifier: Schema.String })]).pipe(Schema.Array, Schema.NullOr, Schema.optionalKey) });
const Oxlintrc = Schema.Struct({ ...JsPlugins.fields, extends: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey), overrides: JsPlugins.pipe(Schema.Array, Schema.optionalKey) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const findManifest = UndefinedOr.liftThrowable(findPackageJSON);

const readJscpd = (workspaceRoot: string, config: string) =>
    spawn(['jscpd', '--debug', '.'], { cwd: workspaceRoot }).pipe(
        Effect.flatMap(Schema.decodeEffect(JscpdOptions)),
        Effect.map(({ pattern, ignore }) => ({
            sources: [config],
            installed: Array.fromNullishOr(findManifest('jscpd', join(workspaceRoot, MANIFEST))),
            inputs: [posix.join('{workspaceRoot}', pattern ?? '**/*'), ...Array.cartesianWith(['!{workspaceRoot}'], ignore, posix.join), posix.join('{workspaceRoot}', config)],
        })),
    );

const readKnip = (manifest: string) =>
    Effect.tryPromise({ try: (): Promise<unknown> => import(new URL('dist/plugins.js', pathToFileURL(manifest)).href), catch: (cause) => new Cause.UnknownError(cause, `${manifest} holds no knip plugin map at dist/plugins.js`) }).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(KnipPlugins)),
        Effect.map(({ Plugins }) => ({
            sources: [MANIFEST],
            installed: [manifest],
            inputs: Array.dedupe(Object.values(Plugins).flatMap(({ config, isRootOnly }) => Array.cartesianWith([isRootOnly ? '{workspaceRoot}' : '{workspaceRoot}/**'], Predicate.isFunction(config) ? [] : config, posix.join))),
        })),
    );

const readWorker = Effect.fnUntraced(function* ({ workspaceRoot, relativize }: Workspace, file: string) {
    const at = join(workspaceRoot, file);
    const unresolved = (cause: unknown) => new Cause.UnknownError(cause, `${file} resolves no @cloudflare/config through cf`);
    const owner = yield* Effect.try({ try: () => createRequire(at).resolve('cf/package.json'), catch: unresolved });
    const manifest = yield* Effect.try({ try: () => findPackageJSON('@cloudflare/config', owner), catch: unresolved }).pipe(Effect.flatMap(Effect.fromNullishOr));
    const { exports } = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(manifest)).pipe(Effect.flatMap(Schema.decodeEffect(PackageExports)));
    const cloudflare = yield* Effect.tryPromise({ try: (): Promise<{ readonly loadConfig: typeof loadConfig }> => import(pathToFileURL(join(dirname(manifest), exports['.'].import)).href), catch: unresolved });
    const { dependencies } = yield* Effect.tryPromise({ try: () => cloudflare.loadConfig(at), catch: (cause) => new Cause.UnknownError(cause, `${file} does not load as a Cloudflare config`) });
    const sources = Array.dedupe([file, ...[...dependencies].map(relativize)]).filter(isContainedRelativePath);
    return { sources, installed: [...Array.fromNullishOr(findManifest('cf', at)), manifest], inputs: Array.cartesianWith(['{workspaceRoot}'], sources, posix.join) };
});

const listReferences = ({ projectReferences = [] }: ParsedCommandLine) => projectReferences.map(({ path: at }) => (extname(at) === '.json' ? at : join(at, TSCONFIG)));

const resolveProgram = ({ relativize }: Workspace, entry: Entry, members: readonly Entry[], external: readonly Entry[], absent: readonly string[]) => {
    const holding = [entry, ...members].filter(({ parsed }) => parsed.fileNames.length > 0);
    const declared = new Set<string>(external.flatMap(({ parsed }) => parsed.fileNames).filter((at) => !/\.(?:d\.[cm]?ts|json)$/u.test(at)));
    const checked = entry.parsed.fileNames.length > 0 || (Array.isReadonlyArrayEmpty(holding) && Array.isReadonlyArrayEmpty(entry.parsed.projectReferences ?? [])) ? [entry] : holding;
    const raws = [entry, ...members].map(({ file, parsed: { raw } }) => ({ from: relativize(dirname(file)), ...Option.getOrElse(Schema.decodeUnknownOption(TsconfigJson)(raw), () => TsconfigJson.make({})) }));
    const placed = holding.map(({ file, loaded, buildInfo, parsed: { options } }) => {
        const offset = options.outDir === undefined || options.rootDir === undefined ? '.' : relative(options.rootDir, dirname(file));
        const base = join(options.outDir ?? dirname(file), isContainedRelativePath(offset) ? offset : '.');
        const scripts = options.emitDeclarationOnly === true ? [] : [join(base, `**/*.{js,cjs,mjs,jsx}${options.sourceMap === true ? '{,.map}' : ''}`), ...(loaded.some((at) => extname(at) === '.json') ? [join(base, '**/*.json')] : [])];
        const declarations = options.declaration === true || options.composite === true ? [join(options.declarationDir ?? base, `**/*.{d.ts,d.cts,d.mts}${options.declarationMap === true ? '{,.map}' : ''}`)] : [];
        const emitted = options.noEmit === true ? [] : [...scripts, ...declarations].map(relativize);
        const informed = buildInfo.map(relativize);
        return { emitted, informed, cleared: Array.isReadonlyArrayEmpty(emitted) || [base, options.declarationDir ?? base].some((at) => isContainedRelativePath(relative(at, dirname(file)))) ? [] : [...emitted, ...informed] };
    });
    return {
        extended: raws.flatMap(({ extends: bases = [] }) => Array.ensure(bases)).filter((spec) => !isRelativePath(spec) && !isAbsolute(spec)),
        included: [
            ...[entry.file, ...absent].map(relativize),
            ...raws
                .flatMap(({ from, files, include = files === undefined ? ['**/*'] : [] }) => include.map((pattern) => posix.join(from, pattern)))
                .map((at) => (/[.*?]/u.test(posix.basename(at)) ? at : posix.join(at, '**/*')))
                .map((at) => (posix.extname(at) === '' ? `${at}.{ts,tsx,mts,cts,js,jsx,mjs,cjs,json}` : at)),
        ],
        commands: checked.map(({ file, parsed: { projectReferences = [] } }) => {
            const named = relative(dirname(entry.file), file);
            const built = projectReferences.length > 0;
            return ['tsc', ...(built ? ['--build'] : []), ...(named === TSCONFIG ? [] : [...(built ? [] : ['-p']), named])];
        }),
        outputs: Array.dedupe(placed.flatMap(Struct.get('emitted'))),
        informed: Array.dedupe(placed.flatMap(Struct.get('informed'))),
        cleared: Array.dedupe(placed.flatMap(Struct.get('cleared'))),
        sources: Array.dedupe([...[entry, ...members, ...external].flatMap<string>(({ chain }) => chain), ...[entry, ...holding].flatMap(({ parsed, loaded }) => [...parsed.fileNames, ...loaded.filter((at) => !declared.has(at))])].map(relativize)).filter(
            (at) => isContainedRelativePath(at) && !at.includes('node_modules/'),
        ),
    };
};

const readPrograms = Effect.fnUntraced(function* (workspace: Workspace, compiler: string, roots: ReadonlySet<string>, manifests: ReadonlyMap<string, { readonly linked: readonly { readonly path: string }[] }>, configs: Array.NonEmptyReadonlyArray<string>) {
    const { workspaceRoot, relativize } = workspace;
    const unopened = (cause: unknown) => new Cause.UnknownError(cause, `${compiler}/sync opens no snapshot of ${workspaceRoot}`);
    const load: (specifier: `${string}/sync`) => { readonly API: typeof API } = createRequire(resolve(workspaceRoot, Array.headNonEmpty(configs)));
    const native = yield* Effect.try({ try: () => load(`${compiler}/sync`), catch: unopened });
    const api = yield* Effect.acquireDisposable(Effect.sync(() => new native.API({ cwd: workspaceRoot })));
    const fs = yield* FileSystem.FileSystem;
    const parsedConfigs = new Map<string, ParsedCommandLine>();
    const parsedConfig = (file: string) => parsedConfigs.getOrInsertComputed(file, (at) => api.parseConfigFile(at));
    const findBuildInfo = (parsed: ParsedCommandLine) => Array.fromNullishOr(api.getTsBuildInfoEmitOutputFilePath({ ...parsed.options, build: Array.isReadonlyArrayNonEmpty(parsed.projectReferences ?? []) }));
    const following = (at: string) => (existsSync(at) ? listReferences(parsedConfig(at)) : []);
    const walk = (pending: readonly string[], next: (at: string) => readonly string[], seen: ReadonlySet<string>): ReadonlySet<string> => Array.match(Array.dedupe(pending.filter((at) => !seen.has(at))), { onEmpty: () => seen, onNonEmpty: (fresh) => walk(fresh.flatMap(next), next, new Set([...seen, ...fresh])) });
    const owners = new Map([...roots].map((root) => [root, root] as const));
    const parseConfig = (config: string) => {
        const file = resolve(workspaceRoot, config);
        const read = parsedConfig(file);
        const owns = (at: string) => findProjectForPath(relativize(at), owners) === dirname(config);
        const local = walk(listReferences(read).filter(owns), (at) => following(at).filter(owns), new Set([file]));
        const owned = [...local].filter((at) => at !== file);
        const references = [...(Array.isReadonlyArrayEmpty(read.fileNames) ? [] : listReferences(read)), ...owned.flatMap(following)];
        const external = [...walk(references, following, local)].filter((at) => !local.has(at));
        const entry: Entry = { file, parsed: read, chain: [file], loaded: read.fileNames, buildInfo: findBuildInfo(read) };
        return { entry, owned, external };
    };
    const reads = configs.map((config) => [config, Result.try({ try: () => parseConfig(config), catch: (cause) => new Cause.UnknownError(cause, `${config} does not parse as a tsconfig`) })] as const);
    const files = yield* Effect.filter(Array.dedupe(Array.getSuccesses(reads.map(([, read]) => read)).flatMap(({ entry, owned, external }) => [entry.file, ...owned, ...external])), (at) => fs.exists(at));
    const snapshot = yield* Effect.acquireDisposable(Effect.try({ try: () => api.createSnapshot({ openProjects: files }), catch: unopened }));
    const opened = new Map(
        yield* Effect.try({
            try: () =>
                files.flatMap((file) =>
                    Array.fromNullishOr(snapshot.getConfiguredProject(file)).map(({ parsedCommandLine, program }): readonly [string, Entry] => [file, { file, parsed: parsedCommandLine, chain: program.getConfigFileNames(), loaded: program.getSourceFileNames(), buildInfo: findBuildInfo(parsedCommandLine) }]),
                ),
            catch: unopened,
        }),
    );
    const members = (listed: readonly string[]) => listed.flatMap((file) => Array.fromNullishOr(opened.get(file)));
    const programs = reads.map(([config, read]) => [config, Result.map(read, ({ entry, owned, external }) => resolveProgram(workspace, opened.get(entry.file) ?? entry, members(owned), members(external), Array.difference([...owned, ...external], [...opened.keys()])))] as const);
    const listed = Array.dedupe(Array.getSuccesses(programs.map(([, program]) => program)).flatMap(Struct.get('sources')));
    const tracked = new Set(yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, listed)));
    const completeProgram = (config: string, manifest: string, { extended, sources, ...program }: ReturnType<typeof resolveProgram>): Program => ({
        ...program,
        sources: Array.dedupe([manifest, ...sources]),
        ignored: sources.filter((at) => !tracked.has(at)),
        installed: [...(manifests.get(manifest)?.linked ?? []).map(Struct.get('path')), ...extended.flatMap((spec) => Array.fromNullishOr(findManifest(spec, join(workspaceRoot, config))))],
    });
    return Record.fromIterableWith(programs, ([config, program]) => [config, Result.map(program, (read) => completeProgram(config, posix.join(posix.dirname(config), MANIFEST), read))]);
}, Effect.scoped);

const readOxlint = Effect.fnUntraced(function* (workspaceRoot: string, exec: string, roots: readonly string[]) {
    const members = roots.filter((root) => root !== '.');
    const [configs, unowned] = yield* Effect.promise(() =>
        Promise.all([
            globWithWorkspaceContext(workspaceRoot, ['**/{.oxlintrc.json,.oxlintrc.jsonc,oxlint.config.ts,oxlint.config.mts}']),
            globWithWorkspaceContext(
                workspaceRoot,
                [SCRIPTS],
                members.map((root) => posix.join(root, '**')),
            ),
        ]),
    );
    const read = Effect.fnUntraced(function* ({ config, inline }: { readonly config: string; readonly inline?: unknown }) {
        const at = join(workspaceRoot, config);
        const unparsed = (cause: unknown) => new Cause.UnknownError(cause, `${config} does not parse as an oxlint configuration`);
        const opened = /\.jsonc?$/u.test(config) ? Effect.try({ try: (): unknown => readJsonFile(at), catch: unparsed }) : Effect.map(Effect.tryPromise({ try: (): Promise<{ readonly default: unknown }> => import(new URL(`?cache=${hashFile(at)}`, pathToFileURL(at)).href), catch: unparsed }), Struct.get('default'));
        const { extends: bases = [], jsPlugins, overrides = [] } = yield* Effect.flatMap(inline === undefined ? opened : Effect.succeed(inline), Schema.decodeUnknownEffect(Oxlintrc));
        const folder = posix.dirname(config);
        const [local, named] = Array.partition(
            [jsPlugins, ...overrides.map(Struct.get('jsPlugins'))].flatMap((plugins) => plugins ?? []),
            (plugin) => {
                const specifier = Predicate.isString(plugin) ? plugin : plugin.specifier;
                return isRelativePath(specifier) ? Result.succeed(posix.join(folder, specifier)) : Result.fail(npa(specifier).name ?? specifier);
            },
        );
        return { files: [config, ...local], named, bases: bases.map((extended) => (Predicate.isString(extended) ? { config: posix.join(folder, extended) } : { config, inline: extended })) };
    });
    const follow = Effect.fnUntraced(function* ({ pending, seen }: { readonly pending: readonly Parameters<typeof read>[0][]; readonly seen: ReadonlySet<string> }) {
        const found = yield* Effect.forEach(pending, read);
        const next = Array.dedupe(found.flatMap(Struct.get('bases'))).filter(({ config, inline }) => inline !== undefined || !seen.has(config));
        return [found, Option.liftPredicate({ pending: next, seen: new Set([...seen, ...next.map(Struct.get('config'))]) }, () => next.length > 0)] as const;
    });
    const governing = yield* Effect.forEach(configs, (config) => Effect.map(Stream.runCollect(Stream.paginate({ pending: [{ config }], seen: new Set([config]) }, follow)), (chain) => ({ config, files: chain.flatMap(Struct.get('files')), named: chain.flatMap(Struct.get('named')) })));
    const backends = ['tsrs', 'oxlint-tsgolint'].filter((name) => findManifest(name, join(workspaceRoot, MANIFEST)) !== undefined);
    return (root: string, { dependsOn, inputs }: Required<Pick<TargetConfiguration, 'dependsOn' | 'inputs'>>) => {
        const held = governing.filter(({ config }) => ancestorDirectories(posix.join(root, TSCONFIG)).includes(posix.dirname(config)) || ancestorDirectories(config).includes(root));
        const nested = root === '.' ? [] : members.flatMap((at) => (ancestorDirectories(at).includes(root) ? ['--ignore-pattern', posix.join(posix.relative(root, at), '**')] : []));
        const command = ['oxlint', ...nested, ...(root === '.' ? unowned : ['.'])];
        const scope = root === '.' ? 'the files no other project folder holding a TypeScript program contains' : 'the files of the project folder';
        const help = { command: `${exec} oxlint --help`, example: { args: ['--type-check'] } };
        const row = {
            executor: 'nx:run-commands',
            options: { command, cwd: root },
            dependsOn,
            inputs: [
                ...inputs,
                ...Array.cartesianWith(['{workspaceRoot}'], [...(root === '.' ? unowned : []), ...held.flatMap(Struct.get('files'))], posix.join),
                ...(root === '.' ? [] : [posix.join('{projectRoot}', SCRIPTS)]),
                { externalDependencies: Array.dedupe(['oxlint', ...backends, ...held.flatMap(Struct.get('named'))]) },
            ],
        };
        return {
            'check--oxlint': {
                ...row,
                cache: true,
                metadata: { technologies: ['oxlint'], description: `Lints ${scope} with oxlint under the rules and options its configuration states, typeAware reading the programs of each file's tsconfig.json and denyWarnings failing on a warning`, help },
            },
            'fix--oxlint': { ...row, options: { ...row.options, command: [...command, '--fix'] }, metadata: { technologies: ['oxlint'], description: `Applies the oxlint fixes to ${scope} with oxlint --fix`, help } },
        };
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes, createDependencies } = infer(import.meta.url, `**/{${TSCONFIG},${MANIFEST},project.json}`, function* (files, workspace) {
    const { compiler, patches, knipConfig, supported } = yield* Schema.decodeUnknownEffect(Options)(workspace.options);
    const { workspaceRoot, exec } = workspace;
    const fs = yield* FileSystem.FileSystem;
    const manager = detectPackageManager(workspaceRoot);
    const catalogs = getCatalogManager(workspaceRoot);
    const base = join(workspaceRoot, MANIFEST);
    const roots = new Set([...new Set(files.map(posix.dirname))].filter((root) => (root === '.' ? files.includes(MANIFEST) : workspace.isProject(root))));
    const held = [...files, ...(yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, ['**/cloudflare.config.ts'])))].filter((file) => roots.has(posix.dirname(file)));
    const manifests = yield* workspace.forEach(
        held.filter((file) => basename(file) === MANIFEST),
        Effect.fnUntraced(function* (file) {
            const at = join(workspaceRoot, file);
            const manifest = readJsonFile<Partial<PackageJson> & { readonly os?: readonly string[]; readonly jscpd?: unknown }>(at);
            const declared = { ...manifest.peerDependencies, ...manifest.optionalDependencies, ...manifest.devDependencies, ...manifest.dependencies };
            const specs = Record.map(declared, (spec, name) => (catalogs?.isCatalogReference(spec) === true ? catalogs.resolveCatalogReference(workspaceRoot, name, spec) : spec));
            const unregistered = Record.keys(Record.filter(specs, (spec) => spec !== null && (URL.canParse(spec) || isRelativePath(spec))));
            const installed = unregistered.flatMap((name) => Array.fromNullishOr(findManifest(name, at)));
            const folders = yield* Effect.forEach(installed, (path) => fs.realPath(dirname(path)), { concurrency: 'unbounded' });
            return { manifest, linked: Array.zipWith(installed, folders, (path, folder) => ({ path, target: workspace.relativize(folder) })) };
        }),
    );
    const edges = manifests.flatMap(([sourceFile, { linked }]) => linked.map(({ target }): RawProjectGraphDependency => ({ source: posix.dirname(sourceFile), target, type: DependencyType.static, sourceFile })));
    yield* workspace.link(() => edges);
    const readIncluded = Effect.fnUntraced(function* ({ included, ignored }: Program) {
        const listed = yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, [...included]));
        return [...roots, ...listed, ...ignored.flatMap((at) => [at, ...Array.fromNullishOr(hashFile(join(workspaceRoot, at)))])];
    });
    const configs = held.filter((file) => basename(file) === TSCONFIG);
    const results = yield* workspace.memoizeAll(configs, (missed) => readPrograms(workspace, compiler, roots, new Map(manifests), missed), readIncluded);
    const read = yield* workspace.forEach(configs, (config) => Effect.flatMap(Effect.fromNullishOr(results[config]), Effect.fromResult));
    const built = read.filter(([, { commands }]) => Array.isReadonlyArrayNonEmpty(commands));
    const oxlint = yield* Effect.transposeOption(
        Option.as(
            Option.fromUndefinedOr(findManifest('oxlint', base)),
            readOxlint(
                workspaceRoot,
                exec,
                built.map(([config]) => posix.dirname(config)),
            ),
        ),
    );
    const synced = findManifest('@nx/js', base) === undefined ? {} : { syncGenerators: ['@nx/js:typescript-sync'] };
    const help = (flag: string) => ({ command: `${exec} tsc --help`, example: { args: [flag] } });
    const programs = built.map(([config, { commands, outputs, informed, cleared, sources, ignored }]) => {
        const root = posix.dirname(config);
        const hashed = Array.difference(sources, Array.fromNullishOr(getRootTsConfigFileName()));
        const typed = {
            dependsOn: ['codegen--*', '^codegen--*', 'typegen--*', '^typegen--*', '^build--tsc'],
            inputs: [...hashed.map((at) => (ignored.includes(at) ? { fileset: posix.join('{workspaceRoot}', at), includeIgnored: true } : posix.join('{workspaceRoot}', at))), `^{projectRoot}/${MANIFEST}`, { dependentTasksOutputFiles: '**/*.{d.ts,d.cts,d.mts}', transitive: true }],
        } satisfies TargetConfiguration;
        const tsc = {
            executor: 'nx:run-commands',
            options: {
                commands: Array.match(cleared, { onEmpty: () => commands, onNonEmpty: (stale) => [{ command: ['node', '--eval', 'for (const at of fs.globSync(process.argv.slice(1))) fs.rmSync(at, { force: true })', ...stale.map((at) => posix.relative(root, at))], forwardAllArgs: false }, ...commands] }),
                cwd: root,
                parallel: false,
            },
            dependsOn: typed.dependsOn,
            cache: true,
            inputs: [...typed.inputs, { externalDependencies: [compiler, ...patches] }],
            outputs: Array.dedupe([...outputs, ...informed]).map((at) => posix.join('{workspaceRoot}', at)),
            ...synced,
        } satisfies TargetConfiguration;
        const targets: Readonly<Record<string, TargetConfiguration>> = Array.isReadonlyArrayEmpty(outputs)
            ? { 'check--tsc': { ...tsc, metadata: { description: 'Type-checks every program of the project with tsc', help: help('--extendedDiagnostics') } } }
            : {
                  'build--tsc': {
                      ...tsc,
                      metadata: {
                          description: Array.isReadonlyArrayEmpty(cleared) ? 'Emits JavaScript and declarations with tsc, type-checking every program it builds' : "Empties its programs' output folders of earlier tsc outputs, then emits JavaScript and declarations with tsc, type-checking every program it builds",
                          help: help('--listEmittedFiles'),
                      },
                  },
                  'check--tsc': { executor: 'nx:noop', dependsOn: ['build--tsc'], inputs: tsc.inputs, metadata: { description: 'Type-checks through the build--tsc compile with tsc', help: help('--extendedDiagnostics') } },
              };
        const project = { metadata: { technologies: ['typescript'] }, targets: { ...targets, ...Option.getOrUndefined(Option.map(oxlint, (lint) => lint(root, typed))) } };
        return [config, { projects: { [root]: project } }] as const;
    });

    const {
        pack,
        to: [flag, ...template],
        lock,
        prune,
    } = MANAGERS[manager];
    const argv = [manager, ...pack];
    const packing = {
        dependsOn: ['codegen--*', 'build--*'],
        cache: true,
        inputs: ['default', `^{projectRoot}/${MANIFEST}`, ...(catalogs?.getCatalogDefinitionFilePaths() ?? []).map((file) => (file === MANIFEST ? { json: posix.join('{workspaceRoot}', file), fields: ['catalog', 'catalogs', 'workspaces'] } : posix.join('{workspaceRoot}', file))), { dependentTasksOutputFiles: '**/*' }],
    } satisfies TargetConfiguration;
    const packages = manifests
        .filter(([file]) => file !== MANIFEST)
        .map(([file, { manifest }]) => {
            const root = posix.dirname(file);
            const targets: Readonly<Record<string, TargetConfiguration>> = {
                [`pack--${manager}`]: {
                    executor: 'nx:run-commands',
                    options: {
                        commands: UndefinedOr.match(
                            UndefinedOr.map(workspace.options.outputPath, (at) => posix.relative(root, at)),
                            {
                                onUndefined: () => [argv],
                                onDefined: (folder) => [{ command: ['node', '--eval', 'fs.mkdirSync(process.argv[1], { recursive: true })', folder], forwardAllArgs: false }, [...argv, flag, posix.join(folder, ...template)]],
                            },
                        ),
                        cwd: root,
                        parallel: false,
                    },
                    ...packing,
                    outputs: [posix.join('{workspaceRoot}', workspace.options.outputPath ?? root, '*.tgz')],
                    metadata: { description: `Packs the package into one tarball named for it with ${argv.join(' ')}`, help: { command: `${argv.join(' ')} --help`, example: { args: ['--json'] } } },
                },
                ...(manifest.private !== true &&
                    findManifest('publint', join(workspaceRoot, file)) !== undefined && {
                        'check--publint': {
                            command: 'publint --strict',
                            options: { cwd: root },
                            ...packing,
                            inputs: [...packing.inputs, { externalDependencies: ['publint'] }],
                            metadata: { description: 'Lints the tarball the package manager packs for npm publish against its package.json with publint, warnings failing through --strict', help: { command: `${exec} publint run --help`, example: { args: ['--level', 'warning'] } } },
                        },
                    }),
                'attach--gh': { dependsOn: [`pack--${manager}`] },
            };
            const tags = (manifest.os ?? []).filter((system) => !system.startsWith('!')).map((system) => `os:${system}`);
            return [file, { projects: { [root]: { tags, ...(manifest.version !== undefined && { release: {}, metadata: { technologies: ['npm'] }, targets }) } } }] as const;
        });

    const scanned = ['.jscpd.json', '.config/jscpd.json', '.config/.jscpd.json', ...manifests.filter(([file, { manifest }]) => file === MANIFEST && manifest.jscpd !== undefined).map(([file]) => file)];
    const checks = yield* workspace.forEach(
        held.filter((file) => file === MANIFEST),
        Effect.fnUntraced(function* () {
            const config = yield* Effect.findFirst(scanned, (at) => fs.exists(join(workspaceRoot, at)));
            const jscpd = yield* Effect.transposeOption(Option.map(config, (at) => workspace.memoize(at, readJscpd(workspaceRoot, at))));
            const knip = yield* Effect.transposeOption(Option.map(Option.fromUndefinedOr(findManifest('knip', base)), (at) => workspace.memoize(at, readKnip(at))));
            const command = ['knip', ...(knipConfig === undefined ? [] : ['--config', knipConfig])];
            const targets = Record.getSomes<string, TargetConfiguration>({
                [`upgrade--${manager}`]: Option.some({
                    options: { supported, lock: lock.map((step) => [manager, step]) },
                    metadata: { description: `Moves every exact version of the catalogs and package manifests to the newest dist-tag head published since, then installs and deduplicates the lockfile with ${manager}`, help: { command: `${exec} nx run --help`, example: { options: { dryRun: true } } } },
                }),
                [`clean--${manager}`]: Option.some({
                    configurations: { cache: { commands: [[manager, ...prune]] } },
                    metadata: {
                        description: `Under configuration cache, removes the packages of the store or cache of ${manager} that no file of a project links with ${manager} ${prune.join(' ')}, every package where installs clone files in place of linking them`,
                        help: { command: `${manager} ${prune.join(' ')} --help`, example: { args: [] } },
                    },
                }),
                'check--jscpd': Option.zipWith(config, jscpd, (at, { inputs }) => ({
                    command: 'jscpd .',
                    cache: true,
                    inputs: [...inputs, { runtime: 'jscpd --version' }],
                    metadata: { technologies: ['jscpd'], description: `Reports code duplicated across the workspace files ${at} selects with jscpd`, help: { command: 'jscpd --help', example: { args: ['--changed'] } } },
                })),
                'check--knip': Option.map(knip, ({ inputs }) => ({
                    executor: 'nx:run-commands',
                    options: { command },
                    cache: true,
                    inputs: [posix.join('{workspaceRoot}', '**/*.{js,mjs,cjs,jsx,ts,tsx,mts,cts,json,jsonc,json5}'), ...inputs, posix.join('{workspaceRoot}', getLockFileName(manager)), { externalDependencies: ['knip'] }],
                    metadata: { technologies: ['knip'], description: `Reports unused files, exports, and dependencies of every workspace package with ${CommandLine.display(command)}`, help: { command: `${exec} knip --help`, example: { args: ['--production'] } } },
                })),
            });
            return { projects: { '.': { metadata: { technologies: [manager] }, targets } } };
        }),
    );
    const workers = yield* workspace.forEach(
        held.filter((file) => basename(file) === 'cloudflare.config.ts' && findManifest('cf', join(workspaceRoot, file)) !== undefined),
        Effect.fnUntraced(function* (file) {
            const root = posix.dirname(file);
            const { inputs } = yield* workspace.memoize(file, readWorker(workspace, file));
            const typed = findManifest('@cloudflare/workers-types', join(workspaceRoot, file)) !== undefined;
            const target = {
                command: typed ? 'cf workers types --include-runtime=false' : 'cf workers types',
                options: { cwd: root },
                cache: true,
                inputs: [...inputs, { externalDependencies: ['cf'] }],
                outputs: ['{projectRoot}/.cloudflare/types'],
                metadata: {
                    description: typed ? `Generates the Worker binding types from ${basename(file)} with cf workers types, runtime types coming from @cloudflare/workers-types` : `Generates the Worker binding and runtime types from ${basename(file)} with cf workers types`,
                    help: { command: `${exec} cf workers types --help`, example: { args: ['--mode', 'production'] } },
                },
            };
            return { projects: { [root]: { metadata: { technologies: ['cloudflare'] }, targets: { 'typegen--cf': target } } } };
        }),
    );
    return [...packages, ...checks, ...programs, ...workers];
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
