import { Buffer } from 'node:buffer';
import { readFile } from 'node:fs/promises';
import { findPackageJSON } from 'node:module';
import { dirname, isAbsolute, join, posix, resolve } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { Worker } from 'node:worker_threads';
import { Array, Cause, Effect, Order, Schema, Struct } from 'effect';
import { normalizePath, type Plugin, type Rolldown } from 'vite';
import type { ArchiveEntry } from '#/archive-worker';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ASSET_REFERENCE = /\bnew\s+URL\s*\(\s*(?:"(?<path>[^"]+)"|'(?<path>[^']+)'|`(?<path>[^`$]+)`)\s*,\s*import\.meta\.url\s*\)|\bjoin\s*\(\s*import\.meta\.dirname\s*,\s*(?:"(?<path>[^"]+)"|'(?<path>[^']+)'|`(?<path>[^`$]+)`)\s*\)/gu;
const DISABLE_EXPERIMENTAL = '--disable-warning=ExperimentalWarning';
const EXTERNAL_ASSET = /^(?:[a-z][a-z\d+.-]*:|[?#])/iu;

// --- [MODELS] --------------------------------------------------------------------------

const PackageManifest = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString }));
const Json = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const seaBootstrapSource = (ownerName: string, entryName: string) => `import { enableCompileCache, flushCompileCache } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { env, report } from 'node:process';
Object.assign(report, { compact: true, excludeEnv: true, filename: 'stderr', reportOnFatalError: true, reportOnUncaughtException: true });
enableCompileCache(join(env.NODE_COMPILE_CACHE || join(tmpdir(), 'node-compile-cache'), ${JSON.stringify(ownerName)}));
await import(${JSON.stringify(`./${entryName}.mjs`)});
flushCompileCache();
`;

const discoverReferencedAssets = (files: readonly (Rolldown.OutputChunk | Rolldown.OutputAsset)[], emittedNames: ReadonlySet<string>): ReadonlyMap<string, string> =>
    new Map(
        files
            .values()
            .flatMap((file) => (file.type === 'chunk' ? Object.entries(file.modules) : []))
            .map(([id, module]) => [id.includes('?') ? id.slice(0, id.indexOf('?')) : id, module] as const)
            .filter(([id]) => isAbsolute(id))
            .flatMap(([id, { code }]) =>
                (code ?? '')
                    .matchAll(ASSET_REFERENCE)
                    .map(({ groups: { path: assetPath = '' } = {} }) => assetPath)
                    .filter((assetPath) => assetPath !== '' && !EXTERNAL_ASSET.test(assetPath))
                    .map((assetPath) => [posix.normalize(normalizePath(assetPath)), resolve(dirname(id), assetPath)] as const)
                    .filter(([vfsPath]) => vfsPath !== '' && vfsPath !== '.' && !vfsPath.startsWith('/') && !vfsPath.startsWith('..') && !emittedNames.has(vfsPath)),
            ),
    );

const buildVfsArchive = Effect.fnUntraced(function* (name: string, bundleEntries: readonly ArchiveEntry[], referencedAssets: ReadonlyMap<string, string>) {
    const assetEntries = yield* Effect.forEach(referencedAssets, ([fileName, file]) => Effect.tryPromise({ try: () => readFile(file), catch: (cause) => new Cause.UnknownError(cause, `failed to read ${file}`) }).pipe(Effect.map((source): ArchiveEntry => ({ fileName, source, method: 'zstd' }))), {
        concurrency: 'unbounded',
    });
    const entries = Array.sortWith([...bundleEntries, ...assetEntries], Struct.get('fileName'), Order.String);
    const worker = yield* Effect.acquireDisposable(Effect.sync(() => new Worker(new URL(import.meta.resolve('#/archive-worker')), { execArgv: [DISABLE_EXPERIMENTAL], workerData: { name, entries } })));
    const reply = yield* Effect.callback<unknown, Cause.UnknownError>((resume) => {
        const settle = (outcome: Effect.Effect<unknown, Cause.UnknownError>) => {
            worker.removeAllListeners();
            resume(outcome);
        };
        worker.once('message', (message: unknown) => settle(Effect.succeed(message)));
        worker.once('error', (cause: Error) => new Cause.UnknownError(cause, `${name}.zip failed to build`).pipe(Effect.fail, settle));
        worker.once('exit', (code: number) => new Cause.UnknownError(code, `${name}.zip worker exited with code ${code}`).pipe(Effect.fail, settle));
        return Effect.sync(() => {
            worker.removeAllListeners();
        });
    });
    return yield* Schema.decodeUnknownEffect(Schema.Uint8Array)(reply);
}, Effect.scoped);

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
            minify: 'oxc',
            sourcemap: true,
            rolldownOptions: {
                input: { [name]: entry },
                output: { entryFileNames: '[name].mjs', codeSplitting: false, minify: { compress: true, mangle: false, codegen: { removeWhitespace: true } } },
            },
        },
        environments: { ssr: { resolve: { noExternal: true } } },
    }),
    generateBundle({ dir }, output) {
        const files = Object.values(output);
        const referencedAssets = discoverReferencedAssets(files, new Set(files.map(Struct.get('fileName'))));
        const bundleEntries: readonly ArchiveEntry[] = files.map((file) => (file.type === 'chunk' ? { fileName: file.fileName, source: Buffer.from(file.code), method: 'store' } : { fileName: file.fileName, source: typeof file.source === 'string' ? Buffer.from(file.source) : file.source, method: 'zstd' }));
        return Effect.gen({ self: this }, function* () {
            const outDir = dir ?? (yield* new Cause.IllegalArgumentError(`${name}: singleExecutable requires an output directory`));
            const entryPath = resolve(this.environment.config.root, entry);
            const manifestPath = findPackageJSON(pathToFileURL(entryPath)) ?? (yield* new Cause.NoSuchElementError(`${entryPath} has no enclosing package.json`));
            this.addWatchFile(manifestPath);
            referencedAssets.forEach((file) => {
                this.addWatchFile(file);
            });
            const [owner, archive] = yield* Effect.all(
                [Effect.tryPromise({ try: () => readFile(manifestPath, 'utf-8'), catch: (cause) => new Cause.UnknownError(cause, `failed to read ${manifestPath}`) }).pipe(Effect.flatMap(Schema.decodeEffect(PackageManifest))), buildVfsArchive(name, bundleEntries, referencedAssets)],
                { concurrency: 'unbounded' },
            );
            const seaConfig = yield* Schema.encodeEffect(Json)({
                main: join(outDir, 'main.mjs'),
                mainFormat: 'module',
                output: join(outDir, name),
                useVfs: true,
                vfsArchive: join(outDir, `${name}.zip`),
                execArgv: [DISABLE_EXPERIMENTAL],
                execArgvExtension: 'none',
            });
            this.emitFile({ type: 'asset', fileName: `${name}.zip`, source: archive });
            this.emitFile({ type: 'asset', fileName: 'main.mjs', source: seaBootstrapSource(owner.name, name) });
            this.emitFile({ type: 'asset', fileName: 'sea.json', source: seaConfig });
        }).pipe(Effect.runPromise);
    },
    writeBundle({ dir }) {
        return Effect.gen(function* () {
            const outDir = dir ?? (yield* new Cause.IllegalArgumentError(`${name}: singleExecutable requires an output directory`));
            const [{ layer }, { run }] = yield* Effect.tryPromise({
                try: () => Promise.all([import('@effect/platform-node/NodeServices'), import('@rasm/process/run')]),
                catch: (cause) => new Cause.UnknownError(cause, 'failed to load SEA build runtime'),
            });
            const executable = join(outDir, name);
            const buildSea = run([process.execPath, DISABLE_EXPERIMENTAL, '--build-sea', join(outDir, 'sea.json')]);
            yield* (process.platform === 'darwin' ? buildSea.pipe(Effect.andThen(run(['strip', '-x', executable])), Effect.andThen(run(['codesign', '--force', '--sign', '-', executable]))) : buildSea).pipe(Effect.provide(layer));
        }).pipe(Effect.runPromise);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExecutable };
