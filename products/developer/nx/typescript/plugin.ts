import { existsSync } from 'node:fs';
import { createRequire, findPackageJSON } from 'node:module';
import { dirname, extname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import { platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import type { loadConfig } from '@cloudflare/config';
import { detectPackageManager, escapeGlob, getPackageManagerCommand, normalizePath, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, getCatalogManager, getLockFileName, globWithWorkspaceContext, hashFile, isRelativePath, type PackageJson } from '@nx/devkit/internal';
import { createPlugin } from '@rasm/nx/plugin';
import type { API, ParsedCommandLine } from '@typescript/native/sync';
import { Array, Cause, Effect, FileSystem, Option, Order, Predicate, Record, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import npa from 'npm-package-arg';
import { getRootTsConfigFileName } from 'nx/src/plugins/js/utils/typescript';

// --- [TYPES] ---------------------------------------------------------------------------

type PackageManifest = Partial<PackageJson> & {
    readonly os?: readonly string[];
    readonly jscpd?: unknown;
};

interface AttwCheckOptions {
    readonly profile?: 'strict' | 'node16' | 'esm-only';
}

type PluginContextArg = Parameters<NonNullable<Parameters<typeof createPlugin<Options, Prepared>>[0]['prepare']>>[2];

interface ProgramInfo {
    readonly included: readonly string[];
    readonly commands: readonly Array.NonEmptyReadonlyArray<string>[];
    readonly outputs: readonly string[];
    readonly informed: readonly string[];
    readonly cleared: readonly string[];
    readonly sources: readonly string[];
    readonly ignored: readonly string[];
    readonly installed: readonly string[];
}

interface OxlintTaskData {
    readonly options: {
        readonly config?: string;
        readonly denyWarnings?: boolean;
        readonly maxWarnings?: number;
        readonly nestedProjectRoots?: readonly string[];
        readonly lintFilePatterns?: readonly string[];
    };
    readonly inputs: NonNullable<TargetConfiguration['inputs']>;
    readonly configFiles: readonly string[];
    readonly installed: readonly string[];
}

interface Prepared {
    readonly manager: ReturnType<typeof detectPackageManager>;
    readonly compilerDeps: readonly string[];
    readonly roots: ReadonlySet<string>;
    readonly tsRoots: ReadonlySet<string>;
    readonly manifestRoots: ReadonlySet<string>;
    readonly manifests: ReadonlyMap<string, PackageManifest>;
    readonly programs: Readonly<Record<string, Result.Result<ProgramInfo, Cause.UnknownError>>>;
    readonly oxlint: { readonly forProject: (root: string) => OxlintTaskData | undefined; readonly unowned: readonly string[]; readonly installed: readonly string[]; readonly help: NonNullable<NonNullable<TargetConfiguration['metadata']>['help']> } | undefined;
    readonly packInputs: NonNullable<TargetConfiguration['inputs']>;
    readonly synced: Pick<TargetConfiguration, 'syncGenerators'>;
    readonly upstreamManifest: string;
    readonly publintAt: (file: string) => string | undefined;
    readonly attwAt: (file: string) => string | undefined;
    readonly cfAt: (file: string) => boolean;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'package.json';
const TSCONFIG = 'tsconfig.json';
const CLOUDFLARE = 'cloudflare.config.ts';
const SCRIPTS = '**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}';
const OXLINT_GLOB = '**/{.oxlintrc.json,.oxlintrc.jsonc,oxlint.config.ts,oxlint.config.mts}';
const JSCPD_FILES = ['.jscpd.json', '.config/jscpd.json', '.config/.jscpd.json'] as const;

const MANAGERS = {
    pnpm: { lock: [['pnpm', 'dedupe']], pending: [], prune: ['pnpm', 'store', 'prune'] },
    npm: {
        lock: [
            ['npm', 'install'],
            ['npm', 'dedupe'],
        ],
        pending: [['npm', 'rebuild']],
        prune: ['npm', 'cache', 'verify'],
    },
    yarn: {
        lock: [
            ['yarn', 'install'],
            ['yarn', 'dedupe'],
        ],
        pending: [],
        prune: ['yarn', 'cache', 'clean'],
    },
    bun: {
        lock: [
            ['bun', 'install'],
            ['bun', 'dedupe'],
        ],
        pending: [['bun', 'install', '--force', '--frozen-lockfile']],
        prune: ['bun', 'pm', 'cache', 'rm'],
    },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        outputPath: Schema.optionalKey(Schema.NonEmptyString),
        compiler: Schema.optionalKey(Schema.NonEmptyString),
        patches: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        oxlintConfig: Schema.optionalKey(Schema.NonEmptyString),
        knipConfig: Schema.optionalKey(Schema.NonEmptyString),
        supported: Schema.optionalKey(
            Schema.Record(
                Schema.String,
                Schema.Struct({
                    package: Schema.String,
                    file: Schema.String,
                    path: Schema.Array(Schema.String),
                }),
            ),
        ),
        buildTargetName: Schema.optionalKey(Schema.NonEmptyString),
        checkTargetName: Schema.optionalKey(Schema.NonEmptyString),
        fixTargetName: Schema.optionalKey(Schema.NonEmptyString),
        packTargetName: Schema.optionalKey(Schema.NonEmptyString),
        typegenTargetName: Schema.optionalKey(Schema.NonEmptyString),
        attachTargetName: Schema.optionalKey(Schema.NonEmptyString),
        cleanTargetName: Schema.optionalKey(Schema.NonEmptyString),
        checkTypescriptTargetName: Schema.optionalKey(Schema.NonEmptyString),
        checkJscpdTargetName: Schema.optionalKey(Schema.NonEmptyString),
        upgradeTargetName: Schema.optionalKey(Schema.NonEmptyString),
        upgradePnpmTargetName: Schema.optionalKey(Schema.NonEmptyString),
        upgradeNpmTargetName: Schema.optionalKey(Schema.NonEmptyString),
        upgradeYarnTargetName: Schema.optionalKey(Schema.NonEmptyString),
        upgradeBunTargetName: Schema.optionalKey(Schema.NonEmptyString),
    }),
) {}

const PackageExports = Schema.fromJsonString(Schema.Struct({ exports: Schema.Struct({ '.': Schema.Struct({ import: Schema.String }) }) }));

const KnipPlugins = Schema.Struct({
    Plugins: Schema.Record(
        Schema.String,
        Schema.Struct({
            config: Schema.Union([Schema.Array(Schema.String), Schema.declare(Predicate.isFunction)]).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            isRootOnly: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        }),
    ),
});

const JscpdConfig = Schema.Struct({
    pattern: Schema.String.pipe(Schema.NullOr, Schema.optionalKey),
    ignore: Schema.Array(Schema.String).pipe(Schema.optionalKey),
});

const TsconfigJson = Schema.Struct({
    extends: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])),
    files: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey),
    include: Schema.String.pipe(Schema.Array, Schema.optionalKey),
});

const JsPlugins = Schema.Struct({
    jsPlugins: Schema.Union([Schema.String, Schema.Struct({ specifier: Schema.String })]).pipe(Schema.Array, Schema.NullOr, Schema.optionalKey),
});

const Oxlintrc = Schema.Struct({
    ...JsPlugins.fields,
    extends: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey),
    overrides: JsPlugins.pipe(Schema.Array, Schema.optionalKey),
    options: Schema.Struct({
        denyWarnings: Schema.optionalKey(Schema.Boolean),
        maxWarnings: Schema.optionalKey(Schema.Finite),
    }).pipe(Schema.optionalKey),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const findManifest = UndefinedOr.liftThrowable(findPackageJSON);

const isPublishable = (manifest: PackageManifest | undefined): boolean => manifest?.version !== undefined && manifest.private !== true;

const typedDependsOn = ({ targetName }: PluginContextArg): string[] => ['codegen{,--*}', '^codegen{,--*}', `${targetName('typegen')}{,--*}`, `^${targetName('typegen')}{,--*}`, `^${targetName('build')}{,--*}`];

const packageNameFromSpecifier = (specifier: string): string => {
    const parts = specifier.split('/');
    const base = specifier.startsWith('@') ? parts.slice(0, 2).join('/') : (parts[0] ?? specifier);
    return npa(base).name ?? base;
};

const hosted = (systems: readonly string[] = []) => !systems.includes(`!${platform}`) && (systems.includes(platform) || systems.every((system) => system.startsWith('!')));

const dedupeInputs = (inputs: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => {
    const [external, kept] = Array.partition(inputs, (entry) => (Predicate.isObject(entry) && 'externalDependencies' in entry && Array.isArray(entry.externalDependencies) ? Result.succeed(entry.externalDependencies) : Result.fail(entry)));
    return external.length > 0 ? [...Array.dedupe(kept), { externalDependencies: Array.dedupe(external.flat()) }] : Array.dedupe(kept);
};

const tscInputs = (program: ProgramInfo, upstreamManifest: string): NonNullable<TargetConfiguration['inputs']> => [
    ...Array.difference(program.sources, Array.fromNullishOr(getRootTsConfigFileName())).map((at) => (program.ignored.includes(at) ? { fileset: posix.join('{workspaceRoot}', at), includeIgnored: true } : posix.join('{workspaceRoot}', at))),
    upstreamManifest,
    { dependentTasksOutputFiles: '**/*.{d.ts,d.cts,d.mts}', transitive: true },
];

const readJscpd = Effect.fnUntraced(function* (workspaceRoot: string, rootManifest: PackageManifest) {
    const config = JSCPD_FILES.find((at) => existsSync(join(workspaceRoot, at))) ?? (rootManifest.jscpd === undefined ? undefined : MANIFEST);
    if (config === undefined) {
        return;
    }
    const raw =
        config === MANIFEST
            ? rootManifest.jscpd
            : yield* Effect.try({
                  try: (): unknown => readJsonFile(join(workspaceRoot, config)),
                  catch: (cause) => new Cause.UnknownError(cause, `${config} does not parse as a jscpd configuration`),
              });
    const { pattern, ignore = [] } = yield* Schema.decodeUnknownEffect(JscpdConfig)(raw).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${config} does not parse as a jscpd configuration`)));
    return {
        file: config,
        installed: Array.fromNullishOr(findManifest('jscpd', join(workspaceRoot, MANIFEST))),
        inputs: [posix.join('{workspaceRoot}', pattern ?? '**/*'), ...Array.cartesianWith(['!{workspaceRoot}'], ignore, posix.join), posix.join('{workspaceRoot}', config), { runtime: 'jscpd --version' }],
    };
});

const readKnip = (manifest: string) =>
    Effect.tryPromise({
        try: (): Promise<unknown> => import(new URL('dist/plugins.js', pathToFileURL(manifest)).href),
        catch: (cause) => new Cause.UnknownError(cause, `${manifest} holds no knip plugin map at dist/plugins.js`),
    }).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(KnipPlugins)),
        Effect.map(({ Plugins }) => ({
            installed: [manifest],
            inputs: Array.dedupe(Record.values(Plugins).flatMap(({ config, isRootOnly }) => Array.cartesianWith([isRootOnly ? '{workspaceRoot}' : '{workspaceRoot}/**'], Predicate.isFunction(config) ? [] : config, posix.join))),
        })),
    );

const readCloudflareTarget = Effect.fnUntraced(function* (file: string, root: string, { workspaceRoot, exec, isContained, relativize }: PluginContextArg, prepared: Prepared) {
    const cfFile = posix.join(root, CLOUDFLARE);
    if (!existsSync(join(workspaceRoot, cfFile)) || !prepared.cfAt(file)) {
        return;
    }
    const at = join(workspaceRoot, cfFile);
    const unresolved = (cause: unknown) => new Cause.UnknownError(cause, `${cfFile} resolves no @cloudflare/config through cf`);
    const owner = yield* Effect.try({ try: () => createRequire(at).resolve('cf/package.json'), catch: unresolved });
    const manifest = yield* Effect.try({ try: () => findPackageJSON('@cloudflare/config', owner), catch: unresolved }).pipe(Effect.flatMap(Effect.fromNullishOr));
    const { exports } = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(manifest)).pipe(Effect.flatMap(Schema.decodeEffect(PackageExports)));
    const cloudflare = yield* Effect.tryPromise({ try: (): Promise<{ readonly loadConfig: typeof loadConfig }> => import(pathToFileURL(join(dirname(manifest), exports['.'].import)).href), catch: unresolved });
    const { dependencies } = yield* Effect.tryPromise({ try: () => cloudflare.loadConfig(at), catch: (cause) => new Cause.UnknownError(cause, `${cfFile} does not load as a Cloudflare config`) });
    const sources = Array.dedupe([cfFile, ...[...dependencies].map(relativize)]).filter(isContained);
    const typed = findManifest('@cloudflare/workers-types', join(workspaceRoot, file)) !== undefined;
    return {
        sources,
        installed: [...Array.fromNullishOr(findManifest('cf', at)), manifest],
        target: {
            command: typed ? 'cf workers types --include-runtime=false' : 'cf workers types',
            options: { cwd: root },
            cache: true,
            inputs: [...Array.cartesianWith(['{workspaceRoot}'], sources, posix.join), { externalDependencies: ['cf'] }],
            outputs: ['{projectRoot}/.cloudflare/types'],
            metadata: {
                description: typed ? 'Generates Worker binding types, runtime types coming from @cloudflare/workers-types' : 'Generates Worker binding and runtime types',
                help: { command: `${exec} cf workers types --help`, example: { args: ['--mode', 'production'] } },
            },
        } satisfies TargetConfiguration,
    };
});

const listReferences = ({ projectReferences = [] }: ParsedCommandLine) => projectReferences.map(({ path: at }) => (extname(at) === '.json' ? at : join(at, TSCONFIG)));

const readPrograms = Effect.fnUntraced(function* ({ workspaceRoot, isContained, relativize }: PluginContextArg, compiler: string, roots: ReadonlySet<string>, configs: Array.NonEmptyReadonlyArray<string>) {
    const unopened = (cause: unknown) => new Cause.UnknownError(cause, `${compiler}/sync opens no snapshot of ${workspaceRoot}`);
    const load: (specifier: `${string}/sync`) => { readonly API: typeof API } = createRequire(resolve(workspaceRoot, Array.headNonEmpty(configs)));
    const native = yield* Effect.try({ try: () => load(`${compiler}/sync`), catch: unopened });
    const api = yield* Effect.acquireDisposable(Effect.sync(() => new native.API({ cwd: workspaceRoot })));
    const fs = yield* FileSystem.FileSystem;
    const parsedConfigs = new Map<string, ParsedCommandLine>();
    const parsedConfig = (file: string) => parsedConfigs.getOrInsertComputed(file, (at) => api.parseConfigFile(at));
    const following = (at: string) => (existsSync(at) ? listReferences(parsedConfig(at)) : []);
    const walk = (pending: readonly string[], next: (at: string) => readonly string[], seen: ReadonlySet<string>): ReadonlySet<string> => Array.match(Array.dedupe(pending.filter((at) => !seen.has(at))), { onEmpty: () => seen, onNonEmpty: (fresh) => walk(fresh.flatMap(next), next, new Set([...seen, ...fresh])) });
    const owners = new Map([...roots].map((root) => [root, root] as const));
    const parseConfig = (config: string) => {
        const file = resolve(workspaceRoot, config);
        const { fileNames } = parsedConfig(file);
        const owns = (at: string) => findProjectForPath(relativize(at), owners) === posix.dirname(config);
        const local = walk([file], (at) => following(at).filter(owns), new Set());
        const references = [...local].flatMap((at) => (at === file && Array.isReadonlyArrayEmpty(fileNames) ? [] : following(at)));
        return { local, external: walk(references, following, local).difference(local) };
    };
    const reads = configs.map((config) => [config, Result.try({ try: () => parseConfig(config), catch: (cause) => new Cause.UnknownError(cause, `${config} does not parse as a tsconfig`) })] as const);
    const files = yield* Effect.filter(Array.dedupe(Array.getSuccesses(reads.map(([, read]) => read)).flatMap(({ local, external }) => [...local, ...external])), (at) => fs.exists(at), { concurrency: 'unbounded' });
    const snapshot = yield* Effect.acquireDisposable(Effect.try({ try: () => api.createSnapshot({ openProjects: files }), catch: unopened }));
    const opened = new Map(
        yield* Effect.try({
            try: () =>
                files.flatMap((file) =>
                    Array.fromNullishOr(snapshot.getConfiguredProject(file)).map(
                        ({ parsedCommandLine: parsed, program }) =>
                            [file, { file, parsed, chain: program.getConfigFileNames(), loaded: program.getSourceFileNames(), buildInfo: Array.fromNullishOr(api.getTsBuildInfoEmitOutputFilePath({ ...parsed.options, build: Array.isReadonlyArrayNonEmpty(parsed.projectReferences ?? []) })) }] as const,
                    ),
                ),
            catch: unopened,
        }),
    );
    const listed = Array.dedupe([...opened.values()].flatMap<string>(({ parsed, chain, loaded }) => [...chain, ...parsed.fileNames, ...loaded]))
        .map(relativize)
        .filter((at) => isContained(at) && !at.includes('node_modules/'));
    const tracked = new Set(yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, listed)));
    const members = (held: ReadonlySet<string>) => [...held].flatMap((at) => Array.fromNullishOr(opened.get(at)));
    const resolveProgram = (config: string, reached: ReturnType<typeof parseConfig>): ProgramInfo => {
        const home = resolve(workspaceRoot, posix.dirname(config));
        const manifest = posix.join(posix.dirname(config), MANIFEST);
        const [local, external] = [members(reached.local), members(reached.external)];
        const holding = local.filter(({ parsed }) => parsed.fileNames.length > 0);
        const own = local.filter(({ file }) => file === resolve(workspaceRoot, config));
        const checked = own.filter(({ parsed: { fileNames, projectReferences = [] } }) => fileNames.length > 0 || holding.length + projectReferences.length === 0);
        const declared = new Set<string>(external.flatMap(({ parsed }) => parsed.fileNames).filter((at) => !/\.(?:d\.[cm]?ts|json)$/u.test(at)));
        const raws = local.map(({ file, parsed: { raw } }) => ({ from: relativize(dirname(file)), ...Option.getOrElse(Schema.decodeUnknownOption(TsconfigJson)(raw), () => TsconfigJson.make({})) }));
        const placed = holding.map(({ file, loaded, buildInfo, parsed: { options } }) => {
            const offset = options.outDir === undefined || options.rootDir === undefined ? '.' : relative(options.rootDir, dirname(file));
            const base = join(options.outDir ?? dirname(file), isContained(offset) ? offset : '.');
            const scripts = options.emitDeclarationOnly === true ? [] : [join(base, `**/*.{js,cjs,mjs,jsx}${options.sourceMap === true ? '{,.map}' : ''}`), ...(loaded.some((at) => extname(at) === '.json') ? [join(base, '**/*.json')] : [])];
            const declarations = options.declaration === true || options.composite === true ? [join(options.declarationDir ?? base, `**/*.{d.ts,d.cts,d.mts}${options.declarationMap === true ? '{,.map}' : ''}`)] : [];
            const emitted = options.noEmit === true ? [] : [...scripts, ...declarations].map(relativize);
            const informed = buildInfo.map(relativize);
            return { emitted, informed, cleared: Array.isReadonlyArrayEmpty(emitted) || [base, options.declarationDir ?? base].some((at) => isContained(relative(at, dirname(file)))) ? [] : [...emitted, ...informed] };
        });
        const read = new Set([...[...local, ...external].flatMap(({ chain }) => chain), ...holding.flatMap<string>(({ parsed, loaded }) => [...parsed.fileNames, ...loaded.filter((at) => !declared.has(at))])].map(relativize));
        const sources = listed.filter((at) => read.has(at));
        const ignored = sources.filter((at) => !tracked.has(at));
        return {
            included: [
                ...[...own.map(Struct.get('file')), ...reached.local.union(reached.external).difference(opened)].map(relativize),
                ...raws
                    .flatMap(({ from, files: named, include = named === undefined ? ['**/*'] : [] }) => include.map((pattern) => posix.join(from, pattern)))
                    .map((at) => (/[.*?]/u.test(posix.basename(at)) ? at : posix.join(at, '**/*')))
                    .map((at) => (posix.extname(at) === '' ? `${at}.{ts,tsx,mts,cts,js,jsx,mjs,cjs,json}` : at)),
            ],
            commands: (checked.length > 0 ? checked : holding).map(({ file, parsed: { projectReferences = [] } }): Array.NonEmptyReadonlyArray<string> => {
                const named = normalizePath(relative(home, file));
                const built = projectReferences.length > 0;
                return ['tsc', ...(built ? ['--build'] : []), ...(named === TSCONFIG ? [] : [...(built ? [] : ['-p']), named])];
            }),
            outputs: Array.dedupe(placed.flatMap(Struct.get('emitted'))),
            informed: Array.dedupe(placed.flatMap(Struct.get('informed'))),
            cleared: Array.dedupe(placed.flatMap(Struct.get('cleared'))),
            sources: Array.dedupe([manifest, ...sources]),
            ignored,
            installed: [
                ...raws
                    .flatMap(({ extends: bases = [] }) => Array.ensure(bases))
                    .filter((spec) => !isRelativePath(spec) && !isAbsolute(spec))
                    .flatMap((spec) => Array.fromNullishOr(findManifest(spec, join(workspaceRoot, config)))),
                ...ignored.map((at) => join(workspaceRoot, at)),
            ],
        };
    };
    return Record.fromIterableWith(reads, ([config, read]) => [config, Result.map(read, (reached) => resolveProgram(config, reached))]);
}, Effect.scoped);

const summarizeOxlintChain = (config: string, chain: readonly { readonly files: readonly string[]; readonly named: readonly string[]; readonly denyWarnings: boolean | undefined; readonly maxWarnings: number | undefined }[]) => ({
    config,
    files: Array.dedupe(chain.flatMap(Struct.get('files'))),
    named: Array.dedupe(chain.flatMap(Struct.get('named'))),
    denyWarnings: chain.find((entry) => entry.denyWarnings !== undefined)?.denyWarnings ?? false,
    maxWarnings: chain.find((entry) => entry.maxWarnings !== undefined)?.maxWarnings,
});

const readOxlint = Effect.fnUntraced(function* ({ workspaceRoot, exec, ancestors }: PluginContextArg, oxlintManifest: string, oxlintConfig: string | undefined, tsRoots: readonly string[], needUnowned: boolean) {
    const members = tsRoots.filter((root) => root !== '.');
    const [configs, unowned] = yield* Effect.promise(() =>
        Promise.all([
            oxlintConfig === undefined ? globWithWorkspaceContext(workspaceRoot, [OXLINT_GLOB]) : Promise.resolve(existsSync(join(workspaceRoot, oxlintConfig)) ? [oxlintConfig] : []),
            needUnowned
                ? globWithWorkspaceContext(
                      workspaceRoot,
                      [SCRIPTS],
                      members.map((root) => posix.join(escapeGlob(root), '**')),
                  )
                : Promise.resolve<string[]>([]),
        ]),
    );
    const read = Effect.fnUntraced(function* ({ config, inline }: { readonly config: string; readonly inline?: unknown }) {
        const at = join(workspaceRoot, config);
        const unparsed = (cause: unknown) => new Cause.UnknownError(cause, `${config} does not parse as an oxlint configuration`);
        const opened = /\.jsonc?$/u.test(config) ? Effect.try({ try: (): unknown => readJsonFile(at), catch: unparsed }) : Effect.map(Effect.tryPromise({ try: (): Promise<{ readonly default: unknown }> => import(new URL(`?cache=${hashFile(at)}`, pathToFileURL(at)).href), catch: unparsed }), Struct.get('default'));
        const { extends: bases = [], jsPlugins, overrides = [], options } = yield* Effect.flatMap(inline === undefined ? opened : Effect.succeed(inline), Schema.decodeUnknownEffect(Oxlintrc));
        const folder = posix.dirname(config);
        const [local, named] = Array.partition(
            [jsPlugins, ...overrides.map(Struct.get('jsPlugins'))].flatMap((plugins) => plugins ?? []),
            (plugin) => {
                const specifier = Predicate.isString(plugin) ? plugin : plugin.specifier;
                return isRelativePath(specifier) ? Result.succeed(posix.join(folder, specifier)) : Result.fail(packageNameFromSpecifier(specifier));
            },
        );
        return {
            files: inline === undefined ? [config, ...local] : local,
            named,
            denyWarnings: options?.denyWarnings,
            maxWarnings: options?.maxWarnings,
            bases: bases.toReversed().map((extended) => (Predicate.isString(extended) ? { config: posix.join(folder, extended) } : { config, inline: extended })),
        };
    });
    const follow = Effect.fnUntraced(function* ({ pending, seen }: { readonly pending: readonly Parameters<typeof read>[0][]; readonly seen: ReadonlySet<string> }) {
        const found = yield* Effect.forEach(pending, read);
        const next = Array.dedupe(found.flatMap(Struct.get('bases'))).filter(({ config, inline }) => inline !== undefined || !seen.has(config));
        return [found, Option.liftPredicate({ pending: next, seen: new Set([...seen, ...next.map(Struct.get('config'))]) }, () => next.length > 0)] as const;
    });
    const governing = yield* Effect.forEach(configs, (config) =>
        Stream.paginate({ pending: [{ config }], seen: new Set([config]) }, follow).pipe(
            Stream.runCollect,
            Effect.map((chain) => summarizeOxlintChain(config, chain)),
        ),
    );
    const backends = ['tsrs', 'oxlint-tsgolint'].filter((name) => findManifest(name, join(workspaceRoot, MANIFEST)) !== undefined);
    const help = { command: `${exec} oxlint --help`, example: { args: ['--type-check'] } };
    const byConfigDepth = Order.mapInput(Order.Number, ({ config }: (typeof governing)[number]) => config.length);
    const forProject = (root: string): OxlintTaskData | undefined => {
        if (root === '.' && unowned.length === 0) {
            return undefined;
        }
        const held = oxlintConfig === undefined ? governing.filter(({ config }) => ancestors(posix.join(root, TSCONFIG)).includes(posix.dirname(config)) || ancestors(config).includes(root)) : governing;
        const ancestorConfigs = held.filter(({ config }) => ancestors(posix.join(root, TSCONFIG)).includes(posix.dirname(config)));
        const deepest = Array.isReadonlyArrayNonEmpty(ancestorConfigs) ? Array.max(ancestorConfigs, byConfigDepth) : undefined;
        const closest = oxlintConfig === undefined ? deepest : held[0];
        const nestedProjectRoots = root === '.' ? [] : members.filter((at) => ancestors(at).includes(root));
        const configFiles = Array.dedupe(held.flatMap(Struct.get('files')));
        return {
            options: {
                ...(oxlintConfig !== undefined && { config: oxlintConfig }),
                ...(closest?.denyWarnings === true && { denyWarnings: true }),
                ...(closest?.maxWarnings !== undefined && { maxWarnings: closest.maxWarnings }),
                ...(nestedProjectRoots.length > 0 && { nestedProjectRoots }),
                ...(root === '.' && { lintFilePatterns: unowned }),
            },
            inputs: [...Array.cartesianWith(['{workspaceRoot}'], [...(root === '.' ? unowned : []), ...configFiles], posix.join), ...(root === '.' ? [] : [posix.join('{projectRoot}', SCRIPTS)]), { externalDependencies: Array.dedupe(['oxlint', ...backends, ...held.flatMap(Struct.get('named'))]) }],
            configFiles,
            installed: [oxlintManifest],
        };
    };
    return { forProject, unowned, installed: [oxlintManifest], help };
});

const hasTypesExport = (value: unknown): boolean => Predicate.isObject(value) && ('types' in value || Object.values(value).some(hasTypesExport));

const hasDeclarations = (manifest: PackageManifest): boolean => manifest.types !== undefined || manifest.typings !== undefined || hasTypesExport(manifest.exports);

const attwOptionsFor = (manifest: PackageManifest | undefined): AttwCheckOptions => (manifest?.type === 'module' ? { profile: 'esm-only' } : {});

const makePackageCheckTarget = (hasPublint: boolean, attwOptions: AttwCheckOptions | undefined, { executor, targetName, exec }: PluginContextArg, packInputs: NonNullable<TargetConfiguration['inputs']>): TargetConfiguration => ({
    executor: executor('check'),
    options: { ...(hasPublint && { publint: true }), ...(attwOptions !== undefined && { attw: attwOptions }) },
    dependsOn: ['codegen{,--*}', `${targetName('build')}{,--*}`],
    cache: true,
    inputs: dedupeInputs([...packInputs, { externalDependencies: [...(hasPublint ? ['publint'] : []), ...(attwOptions === undefined ? [] : ['@arethetypeswrong/cli'])] }]),
    metadata: {
        technologies: [...(hasPublint ? ['publint'] : []), ...(attwOptions === undefined ? [] : ['attw'])],
        description: 'Checks the packed tarball against package.json and TypeScript declaration resolution',
        help: hasPublint ? { command: `${exec} publint run --help`, example: { args: ['--level', 'warning'] } } : { command: `${exec} attw --help`, example: { args: ['--profile', 'esm-only'] } },
    },
});

const makeMemberCheckTarget = ({
    root,
    program,
    isEmitting,
    hasPublint,
    attwOptions,
    oxlintData,
    inputs,
    context,
    prepared,
}: {
    readonly root: string;
    readonly program: ProgramInfo;
    readonly isEmitting: boolean;
    readonly hasPublint: boolean;
    readonly attwOptions: AttwCheckOptions | undefined;
    readonly oxlintData: OxlintTaskData | undefined;
    readonly inputs: NonNullable<TargetConfiguration['inputs']>;
    readonly context: PluginContextArg;
    readonly prepared: Prepared;
}): TargetConfiguration => {
    const hasPackageCheck = hasPublint || attwOptions !== undefined;
    return {
        executor: context.executor('check'),
        options: {
            ...(oxlintData !== undefined && { oxlint: oxlintData.options }),
            ...(!isEmitting && { tsc: { commands: program.commands, cwd: root } }),
            ...(hasPublint && { publint: true }),
            ...(attwOptions !== undefined && { attw: attwOptions }),
        },
        dependsOn: [...typedDependsOn(context), ...(hasPackageCheck ? [`${context.targetName('build')}{,--*}`] : [])],
        cache: true,
        inputs: dedupeInputs([
            ...inputs,
            ...(isEmitting ? [] : [{ externalDependencies: [...prepared.compilerDeps] }]),
            ...(oxlintData === undefined ? [] : oxlintData.inputs),
            ...(hasPackageCheck ? prepared.packInputs : []),
            ...(hasPublint ? [{ externalDependencies: ['publint'] }] : []),
            ...(attwOptions === undefined ? [] : [{ externalDependencies: ['@arethetypeswrong/cli'] }]),
        ]),
        ...(!isEmitting && program.informed.length > 0 && { outputs: program.informed.map((at) => posix.join('{workspaceRoot}', at)) }),
        ...(isEmitting ? {} : prepared.synced),
        metadata: {
            technologies: Array.dedupe(['typescript', ...(oxlintData === undefined ? [] : ['oxlint']), ...(hasPublint ? ['publint'] : []), ...(attwOptions === undefined ? [] : ['attw'])]),
            description: 'Checks TypeScript types, Oxlint rules, and publishable package tarballs',
            help: prepared.oxlint === undefined || oxlintData === undefined ? { command: `${context.exec} tsc --help`, example: { args: ['--extendedDiagnostics'] } } : prepared.oxlint.help,
        },
    };
};

const buildTsconfigNode = Effect.fnUntraced(function* (file: string, root: string, context: PluginContextArg, prepared: Prepared) {
    const readResult = prepared.programs[file];
    if (readResult === undefined) {
        return;
    }
    const { executor, exec, options } = context;
    const program = yield* Effect.fromResult(readResult);
    const isEmitting = program.outputs.length > 0;
    const baseSources = Array.dedupe([...program.sources, ...program.included, posix.join(escapeGlob(root), `**/{${MANIFEST},${TSCONFIG},project.json}`)]);
    const manifest = prepared.manifests.get(root);
    const manifestPath = posix.join(root, MANIFEST);
    const publishable = root !== '.' && isPublishable(manifest);
    const publintManifest = publishable ? prepared.publintAt(manifestPath) : undefined;
    const attwManifest = publishable ? prepared.attwAt(manifestPath) : undefined;
    const hasPublint = publintManifest !== undefined;
    const attwOptions = attwManifest === undefined ? undefined : attwOptionsFor(manifest);
    if (program.commands.length === 0) {
        return !hasPublint && attwOptions === undefined
            ? { sources: baseSources, installed: program.installed }
            : {
                  projects: {
                      [root]: {
                          ...(!prepared.manifestRoots.has(root) && { metadata: { technologies: ['typescript'] } }),
                          targets: [{ verb: 'check', target: makePackageCheckTarget(hasPublint, attwOptions, context, prepared.packInputs) }],
                      },
                  },
                  sources: baseSources,
                  installed: Array.dedupe([...program.installed, ...Array.fromNullishOr(publintManifest), ...Array.fromNullishOr(attwManifest)]),
              };
    }
    const depends = typedDependsOn(context);
    const inputs = tscInputs(program, prepared.upstreamManifest);
    const buildTarget: TargetConfiguration = {
        executor: executor('build'),
        options: {
            commands: program.commands,
            ...(program.cleared.length > 0 && { stale: program.cleared.map((at) => posix.relative(root, at)) }),
            cwd: root,
        },
        dependsOn: depends,
        cache: true,
        inputs: dedupeInputs([...inputs, { externalDependencies: [...prepared.compilerDeps] }]),
        outputs: Array.dedupe([...program.outputs, ...program.informed]).map((at) => posix.join('{workspaceRoot}', at)),
        ...prepared.synced,
        metadata: {
            description: `${Array.isReadonlyArrayEmpty(program.cleared) ? 'Emits' : 'Removes earlier outputs, then emits'} JavaScript and declarations, type-checking every program it builds`,
            help: { command: `${exec} tsc --help`, example: { args: ['--listEmittedFiles'] } },
        },
    };
    if (root === '.') {
        return isEmitting
            ? { projects: { '.': { ...(!prepared.manifestRoots.has('.') && { metadata: { technologies: ['typescript'] } }), targets: [{ verb: 'build', technology: 'typescript', target: buildTarget }] } }, sources: baseSources, installed: program.installed }
            : { sources: baseSources, installed: program.installed };
    }
    const { oxlint } = prepared;
    const oxlintData = oxlint?.forProject(root);
    const targets = [
        ...(isEmitting ? [{ verb: 'build', technology: 'typescript', target: buildTarget }] : []),
        ...(!isEmitting || oxlintData !== undefined || hasPublint || attwOptions !== undefined ? [{ verb: 'check', target: makeMemberCheckTarget({ root, program, isEmitting, hasPublint, attwOptions, oxlintData, inputs, context, prepared }) }] : []),
        ...(oxlint !== undefined && oxlintData !== undefined
            ? [
                  {
                      verb: 'fix',
                      technology: 'oxlint',
                      target: {
                          executor: '@nx/oxlint:lint',
                          options: { fix: true, ...oxlintData.options },
                          dependsOn: depends,
                          inputs: dedupeInputs([...inputs, ...oxlintData.inputs]),
                          metadata: { description: 'Applies oxlint fixes to files of the project folder', help: oxlint.help },
                      } satisfies TargetConfiguration,
                  },
              ]
            : []),
    ];
    return {
        projects: { [root]: { ...(!prepared.manifestRoots.has(root) && { metadata: { technologies: ['typescript'] } }), targets } },
        sources: Array.dedupe([...baseSources, ...(oxlintData?.configFiles ?? []), ...(options.oxlintConfig === undefined && oxlint !== undefined ? [OXLINT_GLOB] : [])]),
        installed: Array.dedupe([...program.installed, ...(oxlintData?.installed ?? []), ...Array.fromNullishOr(publintManifest), ...Array.fromNullishOr(attwManifest)]),
    };
});

const buildMemberPackageNode = Effect.fnUntraced(function* (file: string, root: string, context: PluginContextArg, prepared: Prepared) {
    const { workspaceRoot, executor, targetName, resolveOutput, options } = context;
    const manifest = prepared.manifests.get(root) ?? readJsonFile<PackageManifest>(join(workspaceRoot, file));
    const publishable = isPublishable(manifest);
    const platforms = (manifest.os ?? []).filter((system) => !system.startsWith('!'));
    const hasTs = prepared.tsRoots.has(root);
    const publintManifest = publishable && !hasTs ? prepared.publintAt(file) : undefined;
    const attwManifest = publishable && !hasTs && hasDeclarations(manifest) ? prepared.attwAt(file) : undefined;
    const hasPublint = publintManifest !== undefined;
    const attwOptions = attwManifest === undefined ? undefined : attwOptionsFor(manifest);
    const worker = yield* readCloudflareTarget(file, root, context, prepared);
    const targets = [
        ...(publishable
            ? [
                  {
                      verb: 'pack',
                      release: true,
                      technology: 'npm',
                      target: {
                          executor: executor('pack'),
                          options: { ...(options.outputPath !== undefined && { outputPath: options.outputPath }) },
                          dependsOn: ['codegen{,--*}', `${targetName('build')}{,--*}`],
                          cache: true,
                          inputs: prepared.packInputs,
                          outputs: [posix.join('{workspaceRoot}', escapeGlob(options.outputPath === undefined ? root : resolveOutput(options.outputPath, root)), '*.tgz')],
                          metadata: { description: 'Packs the package tarball', help: { command: `${prepared.manager} pack --help`, example: { args: ['--json'] } } },
                      } satisfies TargetConfiguration,
                  },
              ]
            : []),
        ...(hasPublint || attwOptions !== undefined ? [{ verb: 'check', target: makePackageCheckTarget(hasPublint, attwOptions, context, prepared.packInputs) }] : []),
        ...(worker === undefined ? [] : [{ verb: 'typegen', technology: 'cloudflare', target: worker.target }]),
    ];
    const technologies = Array.dedupe([...(hasTs ? ['typescript'] : []), ...(publishable ? ['npm'] : []), ...(worker === undefined ? [] : ['cloudflare'])]);
    return {
        projects: {
            [root]: {
                ...(publishable && { release: {} }),
                ...((technologies.length > 0 || platforms.length > 0) && {
                    metadata: {
                        ...(technologies.length > 0 && { technologies }),
                        ...(platforms.length > 0 && { platforms }),
                    },
                }),
                ...(targets.length > 0 && { targets }),
            },
        },
        sources: Array.dedupe([escapeGlob(file), escapeGlob(posix.join(root, TSCONFIG)), escapeGlob(posix.join(root, CLOUDFLARE)), ...(worker?.sources ?? []).map(escapeGlob)]),
        installed: Array.dedupe([...(worker?.installed ?? []), ...Array.fromNullishOr(publintManifest), ...Array.fromNullishOr(attwManifest)]),
    };
});

const makeRootCheckTarget = (noEmitProgram: ProgramInfo | undefined, rootOxlint: OxlintTaskData | undefined, knip: { readonly inputs: readonly string[] } | undefined, foreign: readonly string[], context: PluginContextArg, prepared: Prepared): TargetConfiguration => {
    const { exec, executor, options } = context;
    const rootTscInputs = noEmitProgram === undefined ? [] : [...tscInputs(noEmitProgram, prepared.upstreamManifest), { externalDependencies: [...prepared.compilerDeps] }];
    const knipInputs =
        knip === undefined
            ? []
            : [posix.join('{workspaceRoot}', '**/*.{js,mjs,cjs,jsx,ts,tsx,mts,cts,json,jsonc,json5}'), ...knip.inputs, ...(options.knipConfig === undefined ? [] : [posix.join('{workspaceRoot}', options.knipConfig)]), posix.join('{workspaceRoot}', getLockFileName(prepared.manager)), { externalDependencies: ['knip'] }];
    const dependsOn: NonNullable<TargetConfiguration['dependsOn']> = [...(noEmitProgram !== undefined || rootOxlint !== undefined ? typedDependsOn(context) : []), ...(knip === undefined ? [] : [{ projects: ['*', ...foreign], target: 'codegen{,--*}' }])];
    return {
        executor: executor('check'),
        options: {
            ...(rootOxlint !== undefined && { oxlint: rootOxlint.options }),
            ...(noEmitProgram !== undefined && { tsc: { commands: noEmitProgram.commands, cwd: '.' } }),
            ...(knip !== undefined && { knip: { ...(options.knipConfig !== undefined && { config: options.knipConfig }), ...(foreign.length > 0 && { workspaces: foreign }) } }),
        },
        ...(dependsOn.length > 0 && { dependsOn }),
        cache: true,
        inputs: dedupeInputs([...(rootOxlint?.inputs ?? []), ...rootTscInputs, ...knipInputs]),
        ...(noEmitProgram !== undefined && noEmitProgram.informed.length > 0 && { outputs: noEmitProgram.informed.map((at) => posix.join('{workspaceRoot}', at)) }),
        ...(noEmitProgram === undefined ? {} : prepared.synced),
        metadata: {
            technologies: Array.dedupe(['typescript', ...(rootOxlint === undefined ? [] : ['oxlint']), ...(knip === undefined ? [] : ['knip'])]),
            description: 'Checks root TypeScript programs, unowned Oxlint files, and workspace knip analysis',
            help: { command: `${exec} knip --help`, example: { args: ['--production'] } },
        },
    };
};

const collectRootSources = (options: Options, tsRoots: ReadonlySet<string>, rootProgram: ProgramInfo | undefined, rootOxlint: OxlintTaskData | undefined, oxlint: Prepared['oxlint']) => {
    const discoveredOxlint = oxlint === undefined ? [] : [OXLINT_GLOB];
    const oxlintSources = options.oxlintConfig === undefined ? discoveredOxlint : [options.oxlintConfig];
    const memberExclusions = [...tsRoots].filter((at) => at !== '.').map((at) => `!${posix.join(escapeGlob(at), '**')}`);
    return Array.dedupe([
        MANIFEST,
        TSCONFIG,
        ...JSCPD_FILES,
        `*/**/${MANIFEST}`,
        ...(options.knipConfig === undefined ? [] : [options.knipConfig]),
        ...(rootProgram === undefined ? [] : [...rootProgram.sources, ...rootProgram.included]),
        ...(rootOxlint === undefined ? [] : rootOxlint.configFiles),
        ...oxlintSources,
        ...(oxlint === undefined ? [] : [`**/${TSCONFIG}`, SCRIPTS, ...memberExclusions]),
    ]);
};

const buildRootPackageNode = Effect.fnUntraced(function* (context: PluginContextArg, prepared: Prepared) {
    const { workspaceRoot, exec, executor, nxExecutor, options } = context;
    const rootManifest = prepared.manifests.get('.') ?? readJsonFile<PackageManifest>(join(workspaceRoot, MANIFEST));
    const jscpd = yield* readJscpd(workspaceRoot, rootManifest);
    const knipManifest = findManifest('knip', join(workspaceRoot, MANIFEST));
    const knip = knipManifest === undefined ? undefined : yield* readKnip(knipManifest);
    const foreign = [...prepared.manifests.values()].flatMap((manifest) => (hosted(manifest.os) || manifest.name === undefined ? [] : [`!${manifest.name}`]));
    const rootProgramResult = prepared.tsRoots.has('.') ? prepared.programs[TSCONFIG] : undefined;
    const rootProgram = rootProgramResult === undefined ? undefined : yield* Effect.fromResult(rootProgramResult);
    const noEmitProgram = rootProgram !== undefined && rootProgram.commands.length > 0 && rootProgram.outputs.length === 0 ? rootProgram : undefined;
    const { oxlint, manager } = prepared;
    const rootOxlint = oxlint?.forProject('.');
    const { lock, pending, prune } = MANAGERS[manager];
    const unscripted = Array.fromNullishOr(getPackageManagerCommand(manager).ignoreScriptsFlag ?? (manager === 'yarn' ? '--mode=skip-build' : undefined));
    const targets = [
        ...(noEmitProgram !== undefined || rootOxlint !== undefined || knip !== undefined ? [{ verb: 'check', tool: 'typescript', target: makeRootCheckTarget(noEmitProgram, rootOxlint, knip, foreign, context, prepared) }] : []),
        ...(jscpd === undefined
            ? []
            : [
                  {
                      verb: 'check',
                      tool: 'jscpd',
                      technology: 'jscpd',
                      target: {
                          command: 'jscpd .',
                          cache: true,
                          inputs: jscpd.inputs,
                          metadata: {
                              description: `Reports code duplicated across files ${jscpd.file} selects`,
                              help: { command: 'jscpd --help', example: { args: ['--changed'] } },
                          },
                      } satisfies TargetConfiguration,
                  },
              ]),
        ...(rootOxlint !== undefined && oxlint !== undefined
            ? [
                  {
                      verb: 'fix',
                      merge: true,
                      technology: 'oxlint',
                      target: {
                          executor: nxExecutor('run'),
                          options: {
                              commands: [[...exec.split(/\s+/u).filter(String.isNonEmpty), 'oxlint', ...(options.oxlintConfig === undefined ? [] : ['-c', options.oxlintConfig]), '--fix', ...oxlint.unowned]],
                              cwd: '.',
                          },
                          dependsOn: typedDependsOn(context),
                          inputs: dedupeInputs(rootOxlint.inputs),
                          metadata: { description: 'Applies oxlint fixes to files outside every other TypeScript project', help: oxlint.help },
                      } satisfies TargetConfiguration,
                  },
              ]
            : []),
        {
            verb: 'upgrade',
            tool: manager,
            technology: manager,
            target: {
                executor: executor('upgrade'),
                options: { supported: options.supported ?? {}, lock, unscripted, pending },
                metadata: { description: `Upgrades exact dependency pins and updates the ${manager} lockfile`, help: { command: `${exec} nx run --help`, example: { options: { dryRun: true } } } },
            } satisfies TargetConfiguration,
        },
    ];
    return {
        projects: {
            '.': {
                metadata: { technologies: Array.dedupe(['typescript', manager]) },
                targets,
                clean: {
                    cacheCommands: [prune],
                    metadata: {
                        description: `Under configuration cache, removes ${manager} store packages no project hard-links, every package where installs clone files`,
                        help: { command: `${prune.join(' ')} --help`, example: { args: [] } },
                    },
                },
            },
        },
        sources: collectRootSources(options, prepared.tsRoots, rootProgram, rootOxlint, oxlint),
        installed: Array.dedupe([...(jscpd?.installed ?? []), ...(knip?.installed ?? []), ...(rootProgram?.installed ?? []), ...(oxlint?.installed ?? [])]),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: `**/{${TSCONFIG},${MANIFEST},project.json}`,
    versionActions: '@nx/js/src/release/version-actions',
    options: Options,
    prepare: Effect.fnUntraced(function* (missed, options, context) {
        const { workspaceRoot, configFiles, isProject } = context;
        const manager = detectPackageManager(workspaceRoot);
        const compiler = options.compiler ?? 'typescript';
        const base = join(workspaceRoot, MANIFEST);
        const roots = new Set([...new Set(configFiles.map(posix.dirname))].filter((root) => (root === '.' ? configFiles.includes(MANIFEST) : isProject(root))));
        const tsRoots = new Set(configFiles.filter((file) => posix.basename(file) === TSCONFIG && roots.has(posix.dirname(file))).map(posix.dirname));
        const manifestFiles = configFiles.filter((file) => posix.basename(file) === MANIFEST && roots.has(posix.dirname(file)));
        const rootMissed = missed.includes(MANIFEST);
        const missedDirs = new Set(missed.map(posix.dirname));
        const manifests = new Map((rootMissed ? manifestFiles : manifestFiles.filter((file) => missedDirs.has(posix.dirname(file)))).map((file) => [posix.dirname(file), readJsonFile<PackageManifest>(join(workspaceRoot, file))] as const));
        const missedTsconfigs = Array.dedupe([...missed.filter((file) => posix.basename(file) === TSCONFIG && roots.has(posix.dirname(file))), ...(rootMissed && tsRoots.has('.') ? [TSCONFIG] : [])]);
        const programs = Array.isReadonlyArrayNonEmpty(missedTsconfigs) ? yield* readPrograms(context, compiler, roots, missedTsconfigs) : {};
        const oxlintManifest = findManifest('oxlint', base);
        const oxlint = oxlintManifest !== undefined && (missedTsconfigs.length > 0 || rootMissed) ? yield* readOxlint(context, oxlintManifest, options.oxlintConfig, [...tsRoots], rootMissed) : undefined;
        const catalogInputs = (getCatalogManager(workspaceRoot)?.getCatalogDefinitionFilePaths() ?? []).map((file) => (file === MANIFEST ? { json: posix.join('{workspaceRoot}', file), fields: ['catalog', 'catalogs', 'workspaces'] } : posix.join('{workspaceRoot}', file)));
        const namedInputs = context.nxJsonConfiguration.namedInputs ?? {};
        const upstreamManifest = 'manifest' in namedInputs ? '^manifest' : `^{projectRoot}/${MANIFEST}`;
        return {
            manager,
            compilerDeps: [compiler, ...(options.patches ?? [])],
            roots,
            tsRoots,
            manifestRoots: new Set(manifestFiles.map(posix.dirname)),
            manifests,
            programs,
            oxlint,
            packInputs: ['default', upstreamManifest, ...('version' in namedInputs ? ['^version'] : []), ...catalogInputs, { dependentTasksOutputFiles: '**/*' }],
            synced: findManifest('@nx/js', base) === undefined ? {} : { syncGenerators: ['@nx/js:typescript-sync'] },
            upstreamManifest,
            publintAt: (file) => findManifest('publint', join(workspaceRoot, file)),
            attwAt: (file) => findManifest('@arethetypeswrong/cli', join(workspaceRoot, file)),
            cfAt: (file) => findManifest('cf', join(workspaceRoot, file)) !== undefined,
        } satisfies Prepared;
    }),
    nodes: Effect.fnUntraced(function* (file, _options, context, prepared: Prepared) {
        const root = posix.dirname(file);
        const baseName = posix.basename(file);
        if (!prepared.roots.has(root)) {
            return context.unregistered(root, [escapeGlob(file)]);
        }
        if (baseName === TSCONFIG) {
            return yield* buildTsconfigNode(file, root, context, prepared);
        }
        if (baseName === 'project.json') {
            if (prepared.manifestRoots.has(root)) {
                return { sources: [escapeGlob(file)], listings: [escapeGlob(posix.join(root, MANIFEST))] };
            }
            const worker = yield* readCloudflareTarget(file, root, context, prepared);
            return worker === undefined
                ? { sources: [escapeGlob(file), escapeGlob(posix.join(root, CLOUDFLARE))] }
                : {
                      projects: { [root]: { metadata: { technologies: ['cloudflare'] }, targets: [{ verb: 'typegen', technology: 'cloudflare', target: worker.target }] } },
                      sources: Array.dedupe([escapeGlob(file), ...worker.sources.map(escapeGlob)]),
                      installed: worker.installed,
                  };
        }
        return root === '.' ? yield* buildRootPackageNode(context, prepared) : yield* buildMemberPackageNode(file, root, context, prepared);
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
