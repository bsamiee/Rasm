import { Buffer } from 'node:buffer';
import { findPackageJSON } from 'node:module';
import { dirname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import process from 'node:process';
import { buffer } from 'node:stream/consumers';
import { pathToFileURL } from 'node:url';
import { createZipArchive, ZipEntry } from 'node:zlib';
import { run } from '@rasm/process/run';
import { Cause, Effect, FileSystem, Schema } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import { normalizePath, type Plugin, searchForWorkspaceRoot } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ASSET_PATH_PATTERN = /\bnew\s+URL\s*\(\s*(?:"(?<path>[^"]+)"|'(?<path>[^']+)'|`(?<path>[^`$]+)`)\s*,\s*import\.meta\.url\s*\)|\bjoin\s*\(\s*import\.meta\.dirname\s*,\s*(?:"(?<path>[^"]+)"|'(?<path>[^']+)'|`(?<path>[^`$]+)`)\s*\)/gu;

// --- [MODELS] --------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(Schema.Struct({ name: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatMainEntry = (ownerName: string, entryName: string) =>
    [
        "import { enableCompileCache, flushCompileCache } from 'node:module';",
        "import { tmpdir } from 'node:os';",
        "import { join } from 'node:path';",
        "import { env, report } from 'node:process';",
        "Object.assign(report, { compact: true, excludeEnv: true, filename: 'stderr', reportOnFatalError: true, reportOnUncaughtException: true });",
        `enableCompileCache(join(env.NODE_COMPILE_CACHE || join(tmpdir(), 'node-compile-cache'), ${JSON.stringify(ownerName)}));`,
        `await import(${JSON.stringify(`./${entryName}.mjs`)});`,
        'flushCompileCache();',
        '',
    ].join('\n');

const formatSeaConfig = (outDir: string, name: string) =>
    JSON.stringify({
        main: join(outDir, 'main.mjs'),
        mainFormat: 'module',
        output: join(outDir, name),
        useVfs: true,
        vfsArchive: join(outDir, `${name}.zip`),
        execArgv: ['--disable-warning=ExperimentalWarning'],
        execArgvExtension: 'none',
    });

const packArchive = Effect.fnUntraced(function* (name: string, written: readonly (readonly [string, Uint8Array, 'store' | 'zstd'])[], reads: ReadonlyMap<string, string>) {
    const fs = yield* FileSystem.FileSystem;
    const read = yield* Effect.forEach(reads, ([fileName, file]) => Effect.map(fs.readFile(file), (source) => [fileName, source, 'zstd'] as const), { concurrency: 'unbounded' });
    const entries = yield* Effect.forEach([...written, ...read], ([fileName, source, method]) => Effect.tryPromise({ try: () => ZipEntry.create(fileName, source, { method }), catch: (cause) => new Cause.UnknownError(cause, `${fileName} failed to compress into ${name}.zip`) }), { concurrency: 'unbounded' });
    return yield* Effect.tryPromise({ try: () => buffer(createZipArchive(entries)), catch: (cause) => new Cause.UnknownError(cause, `${name}.zip failed to serialize its ${entries.length} entries`) });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const singleExecutable = Effect.fnUntraced(function* (entry: string, name: string) {
    const [context, fs] = yield* Effect.all([Effect.context<ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem>(), FileSystem.FileSystem]);
    const owner = yield* Effect.fromNullishOr(findPackageJSON(pathToFileURL(entry))).pipe(Effect.flatMap(fs.readFileString), Effect.flatMap(Schema.decodeEffect(Manifest)));
    const root = searchForWorkspaceRoot(dirname(entry));
    const mainSource = formatMainEntry(owner.name, name);
    const plugin: Plugin = {
        name: '@rasm/vite/single-executable',
        config: () => ({
            define: { __dirname: 'import.meta.dirname', __filename: 'import.meta.filename' },
            build: {
                ssr: true,
                emitAssets: true,
                minify: 'oxc',
                sourcemap: true,
                rolldownOptions: {
                    input: { [name]: entry },
                    output: {
                        entryFileNames: '[name].mjs',
                        codeSplitting: false,
                        minify: { compress: true, mangle: false, codegen: { removeWhitespace: true } },
                        sourcemapExcludeSources: true,
                        sourcemapPathTransform: (source, map) => normalizePath(relative(root, resolve(dirname(map), source))),
                    },
                },
            },
            ssr: { noExternal: true },
        }),
        generateBundle({ dir }, output) {
            const files = Object.values(output);
            const writtenNames = new Set(files.map(({ fileName }) => fileName));
            const reads = new Map(
                files
                    .values()
                    .flatMap((file) => (file.type === 'chunk' ? Object.entries(file.modules) : []))
                    .filter(([id]) => isAbsolute(id))
                    .flatMap(([id, { code }]) =>
                        (code ?? '')
                            .matchAll(ASSET_PATH_PATTERN)
                            .map(({ groups: { path: assetPath = '' } = {} }) => [posix.normalize(normalizePath(assetPath)), resolve(dirname(id), assetPath)] as const)
                            .filter(([vfsPath]) => vfsPath !== '' && !vfsPath.startsWith('/') && !vfsPath.startsWith('..') && !vfsPath.includes('://') && !writtenNames.has(vfsPath)),
                    ),
            );
            const written = files.map((file) => (file.type === 'chunk' ? ([file.fileName, Buffer.from(file.code), 'store'] as const) : ([file.fileName, typeof file.source === 'string' ? Buffer.from(file.source) : file.source, 'zstd'] as const)));
            return Effect.fromNullishOr(dir).pipe(
                Effect.bindTo('outDir'),
                Effect.bind('archive', () => packArchive(name, written, reads)),
                Effect.flatMap(({ outDir, archive }) =>
                    Effect.sync(() => {
                        this.emitFile({ type: 'asset', fileName: `${name}.zip`, source: archive });
                        this.emitFile({ type: 'asset', fileName: 'main.mjs', source: mainSource });
                        this.emitFile({ type: 'asset', fileName: 'sea.json', source: formatSeaConfig(outDir, name) });
                    }),
                ),
                Effect.runPromiseWith(context),
            );
        },
        writeBundle({ dir }) {
            return Effect.fromNullishOr(dir).pipe(
                Effect.flatMap((outDir) => {
                    const executable = join(outDir, name);
                    const commands: readonly (readonly [string, ...string[]])[] =
                        process.platform === 'darwin'
                            ? [
                                  [process.execPath, '--build-sea', join(outDir, 'sea.json')],
                                  ['strip', '-x', executable],
                                  ['codesign', '--force', '--sign', '-', executable],
                              ]
                            : [[process.execPath, '--build-sea', join(outDir, 'sea.json')]];
                    return Effect.forEach(commands, (argv) => run(argv), { discard: true });
                }),
                Effect.runPromiseWith(context),
            );
        },
    };
    return plugin;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExecutable };
