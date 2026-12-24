import { extname } from 'node:path';
import process, { execPath, platform } from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Formatter, Order, Record, Stream, Struct } from 'effect';
import { Zip } from 'effect/encoding';
import type { Plugin } from 'vite';

// --- [VALUES] --------------------------------------------------------------------------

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
        api: { nx: { inputs: [{ runtime: 'node -p process.version+process.platform+process.arch' }, { env: 'NODE_SEA_EXECUTABLE' }] } },
        config: () => ({
            define: { __dirname: 'import.meta.dirname', __filename: 'import.meta.filename' },
            build: { ssr: entry, emitAssets: true, sourcemap: true, rolldownOptions: { experimental: { resolveNewUrlToAsset: true }, output: { entryFileNames: files.bundle, codeSplitting: false, minify: { mangle: false } } } },
            environments: { ssr: { resolve: { noExternal: true } } },
        }),
        generateBundle: {
            order: 'post',
            handler(_, bundle) {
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
        },
        writeBundle({ dir }) {
            return Effect.fromNullishOr(dir).pipe(
                Effect.flatMap((cwd) => Effect.forEach([[process.env['NODE_SEA_EXECUTABLE'] ?? execPath, '--build-sea', files.config] as const, ...(SIGNING[platform] ?? []).map((step) => [...step, files.executable] as const)], (argv) => run(argv, { cwd }), { discard: true })),
                Effect.provide(layer),
                Effect.runPromise,
            );
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExecutable };
