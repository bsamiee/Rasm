import { extname } from 'node:path';
import { env, execPath, platform } from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Formatter, Glob, Option, Order, Path, Record, Stream, Struct } from 'effect';
import { Zip } from 'effect/encoding';
import { normalizePath, type Plugin } from 'vite';
import { emitFiles } from '#/emit-files';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRNAME_REFERENCE = /\bjoin\s*\(\s*import\.meta\.dirname\s*,\s*(?:"(?<path>[^"]+)"|'(?<path>[^']+)'|`(?<path>[^`$]+)`)\s*\)/gu;
const SIGNING: Partial<Record<NodeJS.Platform, readonly (readonly [string, ...string[]])[]>> = {
    darwin: [
        ['chmod', 'u+w'],
        ['strip', '-x'],
        ['codesign', '--force', '--sign', '-'],
    ],
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const singleExecutable = (entry: string, name: string): Plugin => {
    const files = { bundle: `${name}.mjs`, archive: `${name}.zip`, config: 'sea.json', executable: `${name}${extname(execPath)}` };
    return {
        name: '@rasm/vite/single-executable',
        apply: 'build',
        sharedDuringBuild: true,
        api: { nx: { inputs: [{ runtime: 'node --version' }, { fileset: '{workspaceRoot}/flake.lock' }] } },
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
            return Stream.fromIterable(Array.sortWith(Record.values(bundle), Struct.get('fileName'), Order.String).flatMap((file) => (file.type === 'asset' ? [Zip.file(file.fileName, file.source)] : []))).pipe(
                Stream.pipeThroughChannel(Zip.encode()),
                Stream.mkUint8Array,
                Effect.flatMap((archive) =>
                    Effect.sync(() => {
                        [
                            { fileName: files.archive, source: archive },
                            {
                                fileName: files.config,
                                source: Formatter.formatJson({
                                    main: files.bundle,
                                    mainFormat: 'module',
                                    output: files.executable,
                                    useVfs: true,
                                    useCodeCache: true,
                                    vfsArchive: files.archive,
                                    execArgv: ['--enable-source-maps', '--disable-warning=ExperimentalWarning', '--report-compact', '--report-exclude-env', '--report-filename=stderr', '--report-on-fatalerror', '--report-uncaught-exception'],
                                    execArgvExtension: 'none',
                                }),
                            },
                        ].forEach((file) => {
                            this.emitFile({ type: 'asset', ...file });
                        });
                    }),
                ),
                Effect.runPromise,
            );
        },
        writeBundle({ dir }) {
            return Effect.fromNullishOr(dir).pipe(
                Effect.flatMap((cwd) => Effect.forEach([[env['NODE_SEA_EXECUTABLE'] ?? execPath, '--build-sea', files.config] as const, ...(SIGNING[platform] ?? []).map((step) => [...step, files.executable] as const)], (argv) => run(argv, { cwd }), { discard: true })),
                Effect.provide(layer),
                Effect.runPromise,
            );
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExecutable };
