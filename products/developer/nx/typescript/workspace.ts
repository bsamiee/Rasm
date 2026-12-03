import { createRequire, findPackageJSON } from 'node:module';
import { dirname, join, posix, relative } from 'node:path';
import { pathToFileURL } from 'node:url';
import type { loadConfig } from '@cloudflare/config';
import { normalizePath, type PackageManager, type TargetConfiguration } from '@nx/devkit';
import { getCatalogManager, getLockFileName } from '@nx/devkit/internal';
import { within } from '@rasm/nx/files';
import { caching } from '@rasm/nx/inference';
import { line, spawned } from '@rasm/nx/runtime';
import { Array, Cause, Effect, FileSystem, Option, Record, Schema, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'package.json';
const MANAGERS = {
    npm: { argv: ['npm', 'pack'], to: (at: string) => ['--pack-destination', at], lock: ['install', 'dedupe'], prune: ['cache', 'verify'] },
    pnpm: { argv: ['pnpm', 'pack'], to: (at: string) => ['--out', posix.join(at, '%s.tgz')], lock: ['dedupe'], prune: ['store', 'prune'] },
    yarn: { argv: ['yarn', 'pack'], to: (at: string) => ['--out', posix.join(at, '%s.tgz')], lock: ['install', 'dedupe'], prune: ['cache', 'clean'] },
    bun: { argv: ['bun', 'pm', 'pack'], to: (at: string) => ['--destination', at], lock: ['install', 'dedupe'], prune: ['pm', 'cache', 'rm'] },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(Schema.Struct({ version: Schema.optionalKey(Schema.String), private: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))), os: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))), jscpd: Schema.optionalKey(Schema.Unknown) }));
const Exported = Schema.fromJsonString(Schema.Struct({ exports: Schema.Struct({ '.': Schema.Struct({ import: Schema.String }) }) }));
const Plugged = Schema.Struct({ Plugins: Schema.Record(Schema.String, Schema.Struct({ config: Schema.optionalKey(Schema.Unknown), isRootOnly: Schema.optionalKey(Schema.Boolean) })) });
const Globs = Schema.Array(Schema.String);
const Scanned = Schema.fromJsonString(Schema.Struct({ pattern: Schema.NullOr(Schema.String), ignore: Schema.Array(Schema.String) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const installed = (name: string, base: string) => Option.fromUndefinedOr(UndefinedOr.liftThrowable(findPackageJSON)(name, base));

const inferTarball = (manager: PackageManager, outputPath: string | undefined, workspaceRoot: string, exec: string) => {
    const { argv, to } = MANAGERS[manager];
    const packing = {
        dependsOn: ['codegen--*', 'build--*'],
        cache: true,
        inputs: [
            'default',
            '^{projectRoot}/package.json',
            ...Array.match(
                (getCatalogManager(workspaceRoot)?.getCatalogDefinitionFilePaths() ?? []).filter((file) => file !== MANIFEST),
                { onEmpty: () => [{ json: posix.join('{workspaceRoot}', MANIFEST), fields: ['workspaces'] }], onNonEmpty: (files) => files.map((file) => posix.join('{workspaceRoot}', file)) },
            ),
            { dependentTasksOutputFiles: '**/*' },
        ],
    } satisfies TargetConfiguration;
    return Effect.fnUntraced(function* (root: string) {
        const { version, private: unpublished, os } = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, root, MANIFEST))).pipe(Effect.flatMap(Schema.decodeEffect(Manifest)));
        const tags = os.filter((system) => !system.startsWith('!')).map((system) => `os:${system}`);
        const published = !unpublished && Option.isSome(installed('publint', join(workspaceRoot, root, MANIFEST)));
        const targets: Readonly<Record<string, TargetConfiguration>> = {
            [`pack--${manager}`]: {
                executor: 'nx:run-commands',
                options: {
                    commands: UndefinedOr.match(outputPath, {
                        onUndefined: () => [line(argv)],
                        onDefined: (folder) => [{ command: line(['node', '--eval', 'fs.mkdirSync(process.argv[1], { recursive: true })', posix.relative(root, folder)]), forwardAllArgs: false }, line([...argv, ...to(posix.relative(root, folder))])],
                    }),
                    cwd: root,
                    parallel: false,
                },
                ...packing,
                outputs: [posix.join('{workspaceRoot}', outputPath ?? root, '*.tgz')],
                metadata: { description: `Packs the package into one tarball named for it with ${argv.join(' ')}`, help: { command: `${argv.join(' ')} --help`, example: { args: ['--json'] } } },
            },
            ...(published && {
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
        return Option.liftPredicate({ tags, ...(version !== undefined && { release: {}, metadata: { technologies: ['npm'] }, targets }) }, () => version !== undefined || tags.length > 0);
    });
};

const plugins = Effect.fnUntraced(function* (options: unknown, manifest: string) {
    const pass = yield* caching<{ readonly sources: readonly string[]; readonly installed: readonly string[]; readonly configs: readonly string[] }>({ name: 'typescript-knip.hash', modules: [import.meta.url], options });
    const read = Effect.tryPromise({ try: (): Promise<unknown> => import(new URL('dist/plugins.js', pathToFileURL(manifest)).href), catch: (cause) => new Cause.UnknownError(cause, `${manifest} holds no knip plugin map at dist/plugins.js`) }).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(Plugged)),
        Effect.map(({ Plugins }) => ({ sources: [], installed: [manifest], configs: Array.dedupe(Object.values(Plugins).flatMap(({ config, isRootOnly = false }) => Array.cartesianWith([isRootOnly ? '{workspaceRoot}' : '{workspaceRoot}/**'], Schema.is(Globs)(config) ? config : [], posix.join))) })),
    );
    return (yield* pass.recall(manifest, read)).configs;
});

const inferWorkspace = Effect.fnUntraced(function* (workspaceRoot: string, exec: string, manager: PackageManager, options: { readonly knipConfig?: string; readonly supported: Readonly<Record<string, unknown>> }) {
    const { knipConfig, supported } = options;
    const base = join(workspaceRoot, MANIFEST);
    const { jscpd } = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(base)).pipe(Effect.flatMap(Schema.decodeEffect(Manifest)));
    const { lock, prune } = MANAGERS[manager];
    const knip = line(['knip', ...(UndefinedOr.map(knipConfig, (at) => ['--config', at]) ?? [])]);
    const configured = Option.orElse(yield* Effect.findFirst(['.jscpd.json', '.config/jscpd.json', '.config/.jscpd.json'], (at) => FileSystem.FileSystem.use((fs) => fs.exists(join(workspaceRoot, at)))), () => Option.liftPredicate(MANIFEST, () => jscpd !== undefined));
    const current = yield* Effect.gen(function* () {
        const config = yield* Effect.fromOption(configured);
        const pass = yield* caching<{ readonly sources: readonly string[]; readonly installed: readonly string[] } & typeof Scanned.Type>({ name: 'typescript-jscpd.hash', modules: [import.meta.url], options });
        const scanned = Effect.map(spawned(['jscpd', '--debug', '.'], { cwd: workspaceRoot }).pipe(Effect.flatMap(Schema.decodeEffect(Scanned))), (read) => ({
            sources: [config],
            installed: Option.toArray(installed('jscpd', base)),
            ...read,
        }));
        return yield* pass.recall(config, scanned);
    }).pipe(Effect.catchNoSuchElement);
    const plugged = yield* Effect.transposeOption(Option.map(installed('knip', base), (manifest) => plugins(options, manifest)));
    const checks = Record.getSomes<string, TargetConfiguration>({
        jscpd: Option.zipWith(configured, current, (config, { pattern, ignore }) => ({
            command: 'jscpd .',
            inputs: [posix.join('{workspaceRoot}', pattern ?? '**/*'), ...ignore.map((glob) => `!${posix.join('{workspaceRoot}', glob)}`), posix.join('{workspaceRoot}', config), { runtime: 'jscpd --version' }],
            metadata: { description: `Reports code duplicated across the workspace files ${config} selects with jscpd`, help: { command: 'jscpd --help', example: { args: ['--changed'] } } },
        })),
        knip: Option.map(plugged, (configs) => ({
            command: knip,
            inputs: [posix.join('{workspaceRoot}', '**/*.{js,mjs,cjs,jsx,ts,tsx,mts,cts,json,jsonc,json5}'), ...configs, posix.join('{workspaceRoot}', getLockFileName(manager)), { externalDependencies: ['knip'] }],
            metadata: { description: `Reports unused files, exports, and dependencies of every workspace package with ${knip}`, help: { command: `${exec} knip --help`, example: { args: ['--production'] } } },
        })),
    });
    return {
        metadata: { technologies: [manager] },
        targets: {
            [`upgrade--${manager}`]: {
                options: { supported, lock: lock.map((step) => [manager, step]) },
                metadata: { description: `Moves every exact version of the catalogs and package manifests to the newest dist-tag head published since, then installs and deduplicates the lockfile with ${manager}`, help: { command: `${exec} nx run --help`, example: { options: { dryRun: true } } } },
            },
            [`clean--${manager}`]: {
                configurations: { cache: { commands: [[manager, ...prune]] } },
                metadata: {
                    description: `Under configuration cache, removes the packages of the store or cache of ${manager} that no file of a project links with ${manager} ${prune.join(' ')}, every package where installs clone files in place of linking them`,
                    help: { command: `${manager} ${prune.join(' ')} --help`, example: { args: [] } },
                },
            },
            ...Record.mapEntries(checks, (target, tool): [string, TargetConfiguration] => [`check--${tool}`, { cache: true, ...target, metadata: { technologies: [tool], ...target.metadata } }]),
        },
    };
});

const readWorker = Effect.fnUntraced(function* (workspaceRoot: string, file: string) {
    const fs = yield* FileSystem.FileSystem;
    const at = join(workspaceRoot, file);
    const unresolved = (cause: unknown) => new Cause.UnknownError(cause, `${file} resolves no @cloudflare/config through cf`);
    const configured = yield* Effect.try({ try: () => findPackageJSON('@cloudflare/config', pathToFileURL(createRequire(at).resolve('cf/package.json'))), catch: unresolved }).pipe(Effect.flatMap(Effect.fromNullishOr));
    const { exports } = yield* fs.readFileString(configured).pipe(Effect.flatMap(Schema.decodeEffect(Exported)));
    const cloudflare = yield* Effect.tryPromise({ try: (): Promise<{ readonly loadConfig: typeof loadConfig }> => import(pathToFileURL(join(dirname(configured), exports['.'].import)).href), catch: unresolved });
    const { dependencies } = yield* Effect.tryPromise({ try: () => cloudflare.loadConfig(at), catch: (cause) => new Cause.UnknownError(cause, `${file} does not load as a Cloudflare config`) });
    return { sources: Array.dedupe([file, ...[...dependencies].map((dependency) => normalizePath(relative(workspaceRoot, dependency)))]).filter(within), installed: [...Option.toArray(installed('cf', at)), configured] };
});

const inferWorker = (workspaceRoot: string, exec: string, file: string) => (sources: readonly string[]) => {
    const typed = Option.isSome(installed('@cloudflare/workers-types', join(workspaceRoot, file)));
    return {
        metadata: { technologies: ['cloudflare'] },
        targets: {
            'typegen--cf': {
                command: typed ? 'cf workers types --include-runtime=false' : 'cf workers types',
                options: { cwd: posix.dirname(file) },
                cache: true,
                inputs: [...Array.cartesianWith(['{workspaceRoot}'], sources, posix.join), { externalDependencies: ['cf'] }],
                outputs: ['{projectRoot}/.cloudflare/types'],
                metadata: {
                    description: typed ? `Generates the Worker binding types from ${posix.basename(file)} with cf workers types, runtime types coming from @cloudflare/workers-types` : `Generates the Worker binding and runtime types from ${posix.basename(file)} with cf workers types`,
                    help: { command: `${exec} cf workers types --help`, example: { args: ['--mode', 'production'] } },
                },
            },
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { inferTarball, inferWorker, inferWorkspace, installed, MANIFEST, readWorker };
