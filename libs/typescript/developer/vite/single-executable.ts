import { Buffer } from 'node:buffer';
import { extname, join } from 'node:path';
import process, { execPath, platform } from 'node:process';
import { createZipArchiveSync, ZipEntry } from 'node:zlib';
import { layer } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/child/run';
import { Array, DateTime, Effect, FileSystem, Formatter, Order, Predicate, Record, Struct } from 'effect';
import type { Plugin } from 'vite';

// --- [VALUES] --------------------------------------------------------------------------

const EPOCH = DateTime.toDateUtc(DateTime.makeUnsafe('1980-01-01T00:00:00Z'));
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
                const assets = Array.sortWith(
                    Record.values(bundle).filter((file) => file.type === 'asset'),
                    Struct.get('fileName'),
                    Order.String,
                );
                return Effect.forEach(assets, ({ fileName, source }) => Effect.promise(() => ZipEntry.create(fileName, Predicate.isString(source) ? Buffer.from(source) : source, { modified: EPOCH })), { concurrency: 'unbounded' }).pipe(
                    Effect.flatMap((entries) =>
                        Effect.sync(() => {
                            assets.forEach(({ fileName }) => {
                                Reflect.deleteProperty(bundle, fileName);
                            });
                            [
                                { fileName: files.archive, source: Buffer.concat([...createZipArchiveSync(entries)]) },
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
            return Effect.all([Effect.fromNullishOr(dir), FileSystem.FileSystem]).pipe(
                Effect.flatMap(([cwd, fs]) =>
                    Effect.forEach([[process.env['NODE_SEA_EXECUTABLE'] ?? execPath, '--build-sea', files.config] as const, ...(SIGNING[platform] ?? []).map((step) => [...step, files.executable] as const)], (argv) => run(argv, { cwd }), { discard: true }).pipe(
                        Effect.andThen(Effect.forEach([files.bundle, files.archive, files.config], (file) => fs.remove(join(cwd, file)), { concurrency: 'unbounded', discard: true })),
                    ),
                ),
                Effect.provide(layer),
                Effect.runPromise,
            );
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExecutable };
