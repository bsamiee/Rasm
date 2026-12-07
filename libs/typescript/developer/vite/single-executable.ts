import { Buffer } from 'node:buffer';
import { once } from 'node:events';
import { findPackageJSON } from 'node:module';
import { dirname, isAbsolute, resolve } from 'node:path';
import { execPath, platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import { Worker } from 'node:worker_threads';
import { layer } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/run';
import { Array, Effect, FileSystem, Match, Order, Predicate, Record, Schema, Struct } from 'effect';
import { normalizePath, type Plugin } from 'vite';
import type { ArchiveRequest } from '#/archive-worker';
import { BuildError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ASSET_REFERENCE = /\bnew\s+URL\s*\(\s*(?:"(?<path>[^"]+)"|'(?<path>[^']+)'|`(?<path>[^`$]+)`)\s*,\s*import\.meta\.url\s*\)|\bjoin\s*\(\s*import\.meta\.dirname\s*,\s*(?:"(?<path>[^"]+)"|'(?<path>[^']+)'|`(?<path>[^`$]+)`)\s*\)/gu;
const DISABLE_EXPERIMENTAL = '--disable-warning=ExperimentalWarning';

// --- [MODELS] --------------------------------------------------------------------------

const PackageManifest = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString }));
const Json = Schema.fromJsonString(Schema.Unknown);
const ArchiveReply = Schema.Tuple([Schema.Uint8Array]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const singleExecutable = (entry: string, name: string): Plugin => ({
    name: '@rasm/vite/single-executable',
    apply: 'build',
    sharedDuringBuild: true,
    config: () => ({
        define: { __dirname: 'import.meta.dirname', __filename: 'import.meta.filename' },
        build: {
            ssr: true,
            emitAssets: true,
            sourcemap: true,
            rolldownOptions: {
                input: { [name]: entry },
                output: { entryFileNames: '[name].mjs', codeSplitting: false, minify: { mangle: false } },
            },
        },
        environments: { ssr: { resolve: { noExternal: true } } },
    }),
    generateBundle(_, output) {
        const files = Record.values(output);
        const emitted = new Set(files.map(Struct.get('fileName')));
        const referenced = new Map(
            files
                .values()
                .filter((file) => file.type === 'chunk')
                .flatMap(({ modules }) => Record.toEntries(modules))
                .filter(([id]) => isAbsolute(id))
                .flatMap(([id, { code }]) =>
                    Array.fromNullishOr(code)
                        .values()
                        .flatMap((source) => source.matchAll(ASSET_REFERENCE))
                        .flatMap(({ groups }) => Array.fromNullishOr(groups?.['path']))
                        .filter((path) => !/^(?:[a-z][a-z\d+.-]*:|[?#])/iu.test(path))
                        .map((path) => [normalizePath(path), resolve(dirname(id.replace(/\?.*$/su, '')), path)] as const)
                        .filter(([file]) => file !== '.' && !file.startsWith('/') && !file.startsWith('..') && !emitted.has(file)),
                ),
        );
        return Effect.gen({ self: this }, function* () {
            const fs = yield* FileSystem.FileSystem;
            const manifest = yield* Effect.fromNullishOr(findPackageJSON(pathToFileURL(resolve(this.environment.config.root, entry))));
            [manifest, ...referenced.values()].forEach((file) => {
                this.addWatchFile(file);
            });
            const [owner, assets] = yield* Effect.all([fs.readFileString(manifest).pipe(Effect.flatMap(Schema.decodeEffect(PackageManifest))), Effect.forEach(referenced, ([fileName, file]) => Effect.map(fs.readFile(file), (source) => ({ fileName, source, method: 'zstd' as const })), { concurrency: 'unbounded' })], {
                concurrency: 'unbounded',
            });
            const entries = files.map((file) =>
                Match.value(file).pipe(
                    Match.discriminatorsExhaustive('type')({
                        chunk: ({ fileName, code }) => ({ fileName, source: Buffer.from(code), method: 'store' as const }),
                        asset: ({ fileName, source }) => ({ fileName, source: Predicate.isString(source) ? Buffer.from(source) : source, method: 'zstd' as const }),
                    }),
                ),
            );
            const worker = yield* Effect.acquireDisposable(Effect.sync(() => new Worker(new URL(import.meta.resolve('#/archive-worker')), { execArgv: [DISABLE_EXPERIMENTAL], workerData: { name, entries: Array.sortWith([...entries, ...assets], Struct.get('fileName'), Order.String) } satisfies ArchiveRequest })));
            const [archive] = yield* Effect.tryPromise({ try: (signal) => once(worker, 'message', { signal }), catch: BuildError.of({ _tag: 'Failed' }, `${name}.zip`) }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(ArchiveReply)));
            const sources = {
                [`${name}.zip`]: archive,
                'main.mjs': [
                    "import { enableCompileCache, flushCompileCache } from 'node:module';",
                    "import { tmpdir } from 'node:os';",
                    "import { join } from 'node:path';",
                    "import { env } from 'node:process';",
                    `enableCompileCache(join(env.NODE_COMPILE_CACHE || join(tmpdir(), 'node-compile-cache'), ${yield* Schema.encodeEffect(Json)(owner.name)}));`,
                    `await import(${yield* Schema.encodeEffect(Json)(`./${name}.mjs`)});`,
                    'flushCompileCache();',
                    '',
                ].join('\n'),
                'sea.json': yield* Schema.encodeEffect(Json)({
                    main: 'main.mjs',
                    mainFormat: 'module',
                    output: name,
                    useVfs: true,
                    vfsArchive: `${name}.zip`,
                    execArgv: [DISABLE_EXPERIMENTAL, '--report-compact', '--report-exclude-env', '--report-filename=stderr', '--report-on-fatalerror', '--report-uncaught-exception'],
                    execArgvExtension: 'none',
                }),
            };
            Record.toEntries(sources).forEach(([fileName, source]) => {
                this.emitFile({ type: 'asset', fileName, source });
            });
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise);
    },
    writeBundle({ dir }) {
        return Effect.gen(function* () {
            const cwd = yield* Effect.fromNullishOr(dir);
            yield* run([execPath, DISABLE_EXPERIMENTAL, '--build-sea', 'sea.json'], { cwd });
            yield* Effect.when(run(['strip', '-x', name], { cwd }).pipe(Effect.andThen(run(['codesign', '--force', '--sign', '-', name], { cwd }))), Effect.succeed(platform === 'darwin'));
        }).pipe(Effect.provide(layer), Effect.runPromise);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExecutable };
