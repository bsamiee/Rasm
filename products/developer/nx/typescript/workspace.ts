import { createRequire, findPackageJSON } from 'node:module';
import { dirname, join, posix, relative } from 'node:path';
import { pathToFileURL } from 'node:url';
import type { loadConfig } from '@cloudflare/config';
import { normalizePath, type PackageManager, type ProjectConfiguration, type TargetConfiguration } from '@nx/devkit';
import { getCatalogManager, getLockFileName } from '@nx/devkit/internal';
import { type Anchor, caching, executors, line, manifested, type Pass, projected, type Stated, templated, type Verbs, within } from '@rasm/nx/inference';
import { spawned } from '@rasm/nx/runtime';
import { Array, Cause, Effect, FileSystem, Option, Record, Schema, UndefinedOr } from 'effect';
import collection from '#/executors.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXECUTORS = executors(plugin.name, collection.executors);
const MANIFEST = 'package.json';
const CLOUDFLARE = 'cloudflare.config.ts';
const MANAGERS = {
    npm: { argv: ['npm', 'pack'], to: (at: string) => ['--pack-destination', at], lock: ['install', 'dedupe'], prune: ['cache', 'verify'], stored: [] },
    pnpm: { argv: ['pnpm', 'pack'], to: (at: string) => ['--out', posix.join(at, '%s.tgz')], lock: ['dedupe'], prune: ['store', 'prune'], stored: ['store', 'path'] },
    yarn: { argv: ['yarn', 'pack'], to: (at: string) => ['--out', posix.join(at, '%s.tgz')], lock: ['install', 'dedupe'], prune: ['cache', 'clean'], stored: [] },
    bun: { argv: ['bun', 'pm', 'pack'], to: (at: string) => ['--destination', at], lock: ['install', 'dedupe'], prune: ['pm', 'cache', 'rm'], stored: [] },
} as const satisfies Record<PackageManager, { readonly argv: readonly string[]; readonly to: (at: string) => readonly string[]; readonly lock: readonly string[]; readonly prune: readonly string[]; readonly stored: readonly string[] }>;

// --- [MODELS] --------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(
    Schema.Struct({ version: Schema.optionalKey(Schema.String), private: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))), os: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))), jscpd: Schema.optionalKey(Schema.Unknown) }),
).annotate({
    description: "The version, private, os, and jscpd rows of a project's package.json, npm publish refusing a private package and jscpd reading its configuration from the jscpd row",
});
const Exported = Schema.fromJsonString(Schema.Struct({ exports: Schema.Struct({ '.': Schema.Struct({ import: Schema.String }) }) })).annotate({ description: 'The import entry of the root export of @cloudflare/config, the package cf loads cloudflare.config.ts through' });
const Plugged = Schema.Struct({ Plugins: Schema.Record(Schema.String, Schema.Struct({ config: Schema.optionalKey(Schema.Unknown), isRootOnly: Schema.optionalKey(Schema.Boolean) })) }).annotate({
    description: 'The plugin map knip/dist/plugins.js exports: the config globs of each plugin, relative to every workspace or to the root alone under isRootOnly, a function standing for globs knip computes from a manifest',
});
const Globs = Schema.Array(Schema.String);
const Supported = Schema.Record(
    Schema.String,
    Schema.Struct({
        package: Schema.String.annotate({ description: 'Installed package listing the versions it supports, resolved from the workspace root' }),
        file: Schema.String.annotate({ description: 'JSON file inside that package, or inside its optional dependency installed for this platform' }),
        path: Schema.Array(Schema.String).annotate({ description: 'Keys from the file root to the object holding one key per supported version' }),
    }),
).annotate({ description: 'Pinned names, as a catalog or manifest spells them, whose moves stay among the versions an installed package lists in place of the dist-tag heads', default: {} });
const Scanned = Schema.fromJsonString(Schema.Struct({ pattern: Schema.NullOr(Schema.String), ignore: Schema.Array(Schema.String) })).annotate({
    description: 'The pattern and ignore rows of the merged configuration jscpd --debug prints: the glob of the files jscpd scans, null scanning every file, and the globs under the workspace it skips',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const loaded = Effect.fnUntraced(function* (workspaceRoot: string, root: string) {
    const fs = yield* FileSystem.FileSystem;
    const manifest = fs.readFileString(join(workspaceRoot, root, MANIFEST)).pipe(
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('{}')),
        Effect.flatMap(Schema.decodeEffect(Manifest)),
    );
    return [root, yield* Effect.result(Effect.all({ manifest, stated: manifested(workspaceRoot, root) }, { concurrency: 'unbounded' }))] as const;
});

const resolvable = (name: string, from: string) => UndefinedOr.liftThrowable(findPackageJSON)(name, pathToFileURL(from)) !== undefined;

const tarball = (manager: PackageManager, outputPath: string | undefined, { manifest: { version, private: unpublished, os }, stated }: { readonly manifest: typeof Manifest.Type; readonly stated: Stated }, root: string, released: readonly string[], anchor: Anchor, compiler: string | undefined) => {
    const { argv, to } = MANAGERS[manager];
    const catalogs = getCatalogManager(anchor.workspaceRoot)?.getCatalogDefinitionFilePaths() ?? [];
    const packed = `pack--${manager}`;
    const packing = {
        dependsOn: ['codegen--*', 'build--*'],
        cache: true,
        inputs: [
            'default',
            '^{projectRoot}/package.json',
            ...Array.match(
                catalogs.filter((file) => file !== MANIFEST),
                { onEmpty: () => [{ json: posix.join('{workspaceRoot}', MANIFEST), fields: ['workspaces'] }], onNonEmpty: (files) => files.map((file) => posix.join('{workspaceRoot}', file)) },
            ),
            { dependentTasksOutputFiles: '**/*' },
        ],
    } satisfies TargetConfiguration;
    const verbs: Verbs = {
        pack: {
            [manager]: {
                executor: EXECUTORS.pack,
                options: { ...(manager === 'pnpm' && compiler !== undefined ? { compiler } : {}), ...UndefinedOr.match(outputPath, { onUndefined: () => ({ argv }), onDefined: (at) => ({ argv: [...argv, ...to(posix.relative(root, at))], outputPath: at }) }) },
                ...packing,
                inputs: [...packing.inputs, { externalDependencies: [] }],
                outputs: [templated(root)(posix.join(outputPath ?? root, '*.tgz'))],
                metadata: { description: `Packs the package into one tarball named for it with ${argv.join(' ')}`, help: { command: `${argv.join(' ')} --help`, example: { args: ['--json'] } } },
            },
        },
        ...(!unpublished &&
            resolvable('publint', join(anchor.workspaceRoot, root, MANIFEST)) && {
                check: {
                    publint: {
                        command: 'publint --strict',
                        options: { cwd: root },
                        ...packing,
                        inputs: [...packing.inputs, { externalDependencies: ['publint'] }],
                        metadata: { description: 'Lints the tarball the package manager packs for npm publish against its package.json with publint, warnings failing through --strict', help: { command: `${anchor.exec} publint run --help`, example: { args: ['--level', 'warning'] } } },
                    },
                },
            }),
        attach: { gh: { dependsOn: [packed] } },
    };
    const systems = os.filter((system) => !system.startsWith('!')).map((system) => `os:${system}`);
    return UndefinedOr.match(version, {
        onUndefined: () => Option.map(Option.liftPredicate(systems, Array.isReadonlyArrayNonEmpty), (tags): ProjectConfiguration => ({ root, tags: [...tags] })),
        onDefined: () => Option.some(projected(root, 'npm', verbs, stated, anchor, { tags: [...released, ...systems] })),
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

const workspace = Effect.fnUntraced(function* (anchor: Anchor, manager: PackageManager, { knipConfig, supported }: { readonly knipConfig?: string; readonly supported: typeof Supported.Type }, options: unknown, { manifest: { jscpd }, stated }: { readonly manifest: typeof Manifest.Type; readonly stated: Stated }) {
    const { workspaceRoot } = anchor;
    const { prune } = MANAGERS[manager];
    const pruned = [[manager, ...prune]];
    const lock = getLockFileName(manager);
    const knip = line(['knip', ...(UndefinedOr.map(knipConfig, (at) => ['--config', at]) ?? [])]);
    const configured = Option.orElse(yield* Effect.findFirst(['.jscpd.json', '.config/jscpd.json', '.config/.jscpd.json'], (at) => FileSystem.FileSystem.use((fs) => fs.exists(join(workspaceRoot, at)))), () => Option.liftPredicate(MANIFEST, () => jscpd !== undefined));
    const current = yield* Effect.gen(function* () {
        const config = yield* Effect.fromOption(configured);
        const pass = yield* caching<{ readonly sources: readonly string[]; readonly installed: readonly string[] } & typeof Scanned.Type>({ name: 'typescript-jscpd.hash', modules: [import.meta.url], options });
        const scanned = Effect.map(spawned(['jscpd', '--debug', '.'], { cwd: workspaceRoot }).pipe(Effect.flatMap(Schema.decodeEffect(Scanned))), (read) => ({
            sources: [config],
            installed: Array.fromNullishOr(UndefinedOr.liftThrowable(findPackageJSON)('jscpd', pathToFileURL(join(workspaceRoot, MANIFEST)))),
            ...read,
        }));
        return yield* pass.recall(config, scanned);
    }).pipe(Effect.catchNoSuchElement);
    const plugged = yield* Effect.transposeOption(Option.map(Option.fromUndefinedOr(UndefinedOr.liftThrowable(findPackageJSON)('knip', pathToFileURL(join(workspaceRoot, MANIFEST)))), (manifest) => plugins(options, manifest)));
    const checks = Record.getSomes<string, TargetConfiguration>({
        jscpd: Option.zipWith(configured, current, (config, { pattern, ignore }) => ({
            command: 'jscpd .',
            inputs: [posix.join('{workspaceRoot}', pattern ?? '**/*'), ...ignore.map((glob) => `!${posix.join('{workspaceRoot}', glob)}`), posix.join('{workspaceRoot}', config), { runtime: 'jscpd --version' }, { externalDependencies: [] }],
            metadata: { description: `Reports code duplicated across the workspace files ${config} selects with jscpd`, help: { command: 'jscpd --help', example: { args: ['--changed'] } } },
        })),
        knip: Option.map(plugged, (configs) => ({
            command: knip,
            inputs: [posix.join('{workspaceRoot}', '**/*.{js,mjs,cjs,jsx,ts,tsx,mts,cts,json,jsonc,json5}'), ...configs, posix.join('{workspaceRoot}', lock), { externalDependencies: ['knip'] }],
            metadata: { description: `Reports unused files, exports, and dependencies of every workspace package with ${knip}`, help: { command: `${anchor.exec} knip --help`, example: { args: ['--production'] } } },
        })),
    });
    return projected(
        '.',
        manager,
        {
            upgrade: {
                [manager]: {
                    executor: EXECUTORS.upgrade,
                    options: { catalogs: getCatalogManager(workspaceRoot)?.getCatalogDefinitionFilePaths() ?? [], supported },
                    inputs: [{ externalDependencies: [] }],
                    metadata: { description: `Moves every exact version of the catalogs and package manifests to the newest dist-tag head published since, then installs and deduplicates the lockfile with ${manager}`, help: { command: `${anchor.exec} nx run --help`, example: { options: { dryRun: true } } } },
                },
            },
            clean: {
                [manager]: {
                    configurations: { cache: { commands: pruned } },
                    metadata: {
                        description: `Under configuration cache, removes the packages of the store or cache of ${manager} that no file of a project links with ${manager} ${prune.join(' ')}, every package where installs clone files in place of linking them`,
                        help: { command: `${manager} ${prune.join(' ')} --help`, example: { args: [] } },
                    },
                },
            },
            check: Record.map(checks, (target, tool): TargetConfiguration => ({ options: { cwd: '.' }, cache: true, ...target, metadata: { technologies: [tool], ...target.metadata } })),
        },
        stated,
        anchor,
    );
});

const worker = Effect.fnUntraced(function* (anchor: Anchor, stated: Stated, file: string, recall: Pass<{ readonly sources: readonly string[]; readonly installed: readonly string[] }>['recall']) {
    const fs = yield* FileSystem.FileSystem;
    const [root, at] = [dirname(file), join(anchor.workspaceRoot, file)];
    const unresolved = (cause: unknown) => new Cause.UnknownError(cause, `${file} resolves no @cloudflare/config through cf`);
    const read = Effect.gen(function* () {
        const configured = yield* Effect.try({ try: () => findPackageJSON('@cloudflare/config', pathToFileURL(createRequire(at).resolve('cf/package.json'))), catch: unresolved }).pipe(Effect.flatMap(Effect.fromNullishOr));
        const { exports } = yield* fs.readFileString(configured).pipe(Effect.flatMap(Schema.decodeEffect(Exported)));
        const cloudflare = yield* Effect.tryPromise({ try: (): Promise<{ readonly loadConfig: typeof loadConfig }> => import(pathToFileURL(join(dirname(configured), exports['.'].import)).href), catch: unresolved });
        const { dependencies } = yield* Effect.tryPromise({ try: () => cloudflare.loadConfig(at), catch: (cause) => new Cause.UnknownError(cause, `${file} does not load as a Cloudflare config`) });
        return { sources: Array.dedupe([file, ...[...dependencies].map((dependency) => normalizePath(relative(anchor.workspaceRoot, dependency)))]).filter(within), installed: [...Array.fromNullishOr(UndefinedOr.liftThrowable(findPackageJSON)('cf', pathToFileURL(at))), configured] };
    });
    const { sources } = yield* recall(file, read);
    const typed = resolvable('@cloudflare/workers-types', at);
    return projected(
        root,
        'cloudflare',
        {
            typegen: {
                cf: {
                    command: typed ? 'cf workers types --include-runtime=false' : 'cf workers types',
                    options: { cwd: root },
                    cache: true,
                    inputs: [...Array.cartesianWith(['{workspaceRoot}'], sources, posix.join), { externalDependencies: ['cf'] }],
                    outputs: ['{projectRoot}/.cloudflare/types'],
                    metadata: {
                        description: typed ? `Generates the Worker binding types from ${CLOUDFLARE} with cf workers types, runtime types coming from @cloudflare/workers-types` : `Generates the Worker binding and runtime types from ${CLOUDFLARE} with cf workers types`,
                        help: { command: `${anchor.exec} cf workers types --help`, example: { args: ['--mode', 'production'] } },
                    },
                },
            },
        },
        stated,
        anchor,
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CLOUDFLARE, loaded, MANAGERS, MANIFEST, resolvable, Supported, tarball, worker, workspace };
