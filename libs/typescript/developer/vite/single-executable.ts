import { extname, join } from 'node:path';
import process, { arch, execPath, platform, version } from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem, Formatter, Order, Predicate, Record, Result, Stream, Struct } from 'effect';
import { Zip } from 'effect/encoding';
import { CommandLine } from 'effect/process';
import { mergeConfig, type Plugin } from 'vite';
import { nxTask } from '#/nx-task';

// --- [OPERATIONS] ----------------------------------------------------------------------

const singleExecutable = ({
    entry,
    name,
    node,
    execArgv = ['--enable-source-maps', '--disable-warning=ExperimentalWarning', '--no-turbo-fast-api-calls', '--report-compact', '--report-exclude-env', '--report-filename=stderr', '--report-on-fatalerror', '--report-uncaught-exception'],
    execArgvExtension = 'none',
    finish = platform === 'darwin'
        ? [
              ['strip', '-x'],
              ['codesign', '--force', '--sign', '-'],
          ]
        : [],
}: {
    readonly entry: string;
    readonly name: string;
    readonly node?: string | { readonly env: string } | undefined;
    readonly execArgv?: readonly string[] | undefined;
    readonly execArgvExtension?: 'none' | 'env' | 'cli' | undefined;
    readonly finish?: readonly Array.NonEmptyReadonlyArray<string>[] | undefined;
}): Plugin => {
    const { binary = execPath, command, inputs } = Predicate.isObject(node) ? { binary: process.env[node.env], command: `"\${${node.env}:-false}"`, inputs: [node] } : { binary: node, command: Result.getOrThrow(CommandLine.join([node ?? 'false'])), inputs: [] };
    const identity = `${command} -p process.version+process.platform+process.arch || echo ${version}${platform}${arch}`;
    const files = { bundle: `${name}.mjs`, main: `${name}.main.mjs`, archive: `${name}.zip`, config: 'sea.json', executable: `${name}${extname(binary)}` };
    return {
        ...nxTask({ inputs: [{ runtime: identity }, ...inputs] }),
        name: 'vite/single-executable',
        apply: 'build',
        config(userConfig) {
            Object.assign(
                userConfig,
                mergeConfig(
                    {
                        define: { __dirname: 'import.meta.dirname', __filename: 'import.meta.filename', 'import.meta.main': 'true' },
                        build: { target: 'esnext', sourcemap: true, rolldownOptions: { experimental: { resolveNewUrlToAsset: true }, output: { codeSplitting: false, ...(userConfig.build?.minify === undefined && { minify: { mangle: false } }) } } },
                    },
                    userConfig,
                ),
            );
            return { build: { ssr: entry, emitAssets: true, rolldownOptions: { output: { entryFileNames: files.bundle } } }, environments: { ssr: { resolve: { noExternal: true } } } };
        },
        outputOptions({ sourcemap }) {
            return sourcemap === 'hidden' ? this.error(`build.sourcemap hidden leaves out the link ${files.executable} finds its map by`) : null;
        },
        generateBundle: {
            order: 'post',
            handler(_, bundle) {
                const packed = Array.sortWith(Record.values(bundle), Struct.get('fileName'), Order.String);
                return Effect.gen({ self: this }, function* () {
                    const archive = yield* Stream.fromIterable(packed.map((file) => Zip.file(file.fileName, file.type === 'asset' ? file.source : file.code))).pipe(Stream.pipeThroughChannel(Zip.encode()), Stream.mkUint8Array);
                    packed.forEach(({ fileName }) => {
                        Reflect.deleteProperty(bundle, fileName);
                    });
                    const emit = (fileName: string, source: string | Uint8Array) => this.emitFile({ type: 'asset', fileName, source });
                    emit(files.archive, archive);
                    emit(files.main, `import { enableCompileCache, flushCompileCache } from 'node:module';\nenableCompileCache();\nawait import(${Formatter.formatJson(`./${files.bundle}`)});\nflushCompileCache();\n`);
                    emit(files.config, Formatter.formatJson({ main: files.main, mainFormat: 'module', output: files.executable, useVfs: true, vfsArchive: files.archive, execArgv, execArgvExtension }));
                }).pipe(Effect.runPromise);
            },
        },
        writeBundle({ dir }) {
            return Effect.gen(function* () {
                const fs = yield* FileSystem.FileSystem;
                const cwd = yield* Effect.fromNullishOr(dir);
                yield* runProcess([binary, '--build-sea', files.config], { cwd });
                yield* fs.chmod(join(cwd, files.executable), 0o755);
                yield* Effect.forEach(finish, (step) => runProcess([...step, files.executable], { cwd }), { discard: true });
                yield* Effect.forEach([files.main, files.archive, files.config], (file) => fs.remove(join(cwd, file)), { concurrency: 'unbounded', discard: true });
            }).pipe(Effect.provide(layer), Effect.runPromise);
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExecutable };
