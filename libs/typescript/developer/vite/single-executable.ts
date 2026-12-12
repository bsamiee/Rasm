import { findPackageJSON } from 'node:module';
import { extname } from 'node:path';
import { execPath, platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Formatter, Glob, Match, Option, Order, Path, Record, Schema, Stream, Struct } from 'effect';
import { Zip } from 'effect/encoding';
import { normalizePath, type Plugin } from 'vite';
import { emitFiles } from '#/emit-files';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRNAME_REFERENCE = /\bjoin\s*\(\s*import\.meta\.dirname\s*,\s*(?:"(?<path>[^"]+)"|'(?<path>[^']+)'|`(?<path>[^`$]+)`)\s*\)/gu;
const SIGNING: Partial<Record<NodeJS.Platform, readonly (readonly [string, ...string[]])[]>> = {
    darwin: [
        ['chmod', 'u+w'], // Node copies its executable's read-only store mode into the SEA.
        ['strip', '-x'],
        ['codesign', '--force', '--sign', '-'],
    ],
};

// --- [MODELS] --------------------------------------------------------------------------

const PackageManifest = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const singleExecutable = (entry: string, name: string): Plugin => {
    const files = { bundle: `${name}.mjs`, main: 'main.mjs', archive: `${name}.zip`, config: 'sea.json', executable: `${name}${extname(execPath)}` };
    return {
        name: '@rasm/vite/single-executable',
        apply: 'build',
        sharedDuringBuild: true,
        config: () => ({
            define: { __dirname: 'import.meta.dirname', __filename: 'import.meta.filename' },
            build: {
                ssr: entry,
                emitAssets: true,
                sourcemap: true,
                rolldownOptions: {
                    experimental: { resolveNewUrlToAsset: true },
                    output: { entryFileNames: files.bundle, codeSplitting: false, minify: { mangle: false } },
                },
            },
            environments: { ssr: { resolve: { noExternal: true } } },
        }),
        renderChunk(_, { modules }) {
            return Effect.gen({ self: this }, function* () {
                const path = yield* Path.Path;
                const emitted = yield* Effect.forEach(
                    Record.toEntries(modules)
                        .values()
                        .filter(([id]) => path.isAbsolute(id))
                        .flatMap(([id, { code }]) => Array.fromNullishOr(code).map((source) => ({ root: path.dirname(id), source })))
                        .flatMap(({ root, source }) =>
                            source
                                .matchAll(DIRNAME_REFERENCE)
                                .flatMap(({ groups }) => Array.fromNullishOr(groups?.['path']))
                                .flatMap((literal) => Option.toArray(path.resolveWithin(root, literal)))
                                .map((file) => ({ root, include: [Glob.escape(normalizePath(path.relative(root, file)))] })),
                        ),
                    (options) => emitFiles(this, options),
                    { concurrency: 'unbounded' },
                );
                emitted.flat().forEach(({ originalFileName }) => {
                    this.addWatchFile(originalFileName);
                });
                return null;
            }).pipe(Effect.provide(layer), Effect.runPromise);
        },
        generateBundle(_, bundle) {
            return Effect.gen({ self: this }, function* () {
                const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
                const manifest = yield* Effect.fromNullishOr(findPackageJSON(pathToFileURL(path.resolve(this.environment.config.root, entry))));
                this.addWatchFile(manifest);
                const owner = yield* fs.readFileString(manifest).pipe(Effect.flatMap(Schema.decodeEffect(PackageManifest)));
                const sources = {
                    [files.archive]: yield* Stream.fromIterable(
                        Array.sortWith(Record.values(bundle), Struct.get('fileName'), Order.String).map((file) =>
                            Match.value(file).pipe(
                                Match.discriminatorsExhaustive('type')({
                                    chunk: ({ fileName, code }) => Zip.file(fileName, code, { method: 'Store' }),
                                    asset: ({ fileName, source }) => Zip.file(fileName, source),
                                }),
                            ),
                        ),
                    ).pipe(Stream.pipeThroughChannel(Zip.encode()), Stream.mkUint8Array),
                    [files.main]: [
                        "import { enableCompileCache, flushCompileCache } from 'node:module';",
                        "import { tmpdir } from 'node:os';",
                        "import { join } from 'node:path';",
                        "import { env } from 'node:process';",
                        `enableCompileCache(join(env.NODE_COMPILE_CACHE || join(tmpdir(), 'node-compile-cache'), ${Formatter.formatJson(owner.name)}));`,
                        `await import(${Formatter.formatJson(`./${files.bundle}`)});`,
                        'flushCompileCache();',
                        '',
                    ].join('\n'),
                    [files.config]: Formatter.formatJson({
                        main: files.main,
                        mainFormat: 'module',
                        output: files.executable,
                        useVfs: true,
                        vfsArchive: files.archive,
                        execArgv: ['--disable-warning=ExperimentalWarning', '--report-compact', '--report-exclude-env', '--report-filename=stderr', '--report-on-fatalerror', '--report-uncaught-exception'],
                        execArgvExtension: 'none',
                    }),
                };
                Record.toEntries(sources).forEach(([fileName, source]) => {
                    this.emitFile({ type: 'asset', fileName, source });
                });
            }).pipe(Effect.provide(layer), Effect.runPromise);
        },
        writeBundle({ dir }) {
            return Effect.fromNullishOr(dir).pipe(
                Effect.flatMap((cwd) => Effect.forEach([[execPath, '--build-sea', files.config] as const, ...(SIGNING[platform] ?? []).map((step) => [...step, files.executable] as const)], (argv) => run(argv, { cwd }), { discard: true })),
                Effect.provide(layer),
                Effect.runPromise,
            );
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExecutable };
