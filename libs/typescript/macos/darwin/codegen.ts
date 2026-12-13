import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Config, Effect, FileSystem, Option, Path, PlatformError, Schema, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PRODUCT = 'DarwinExports';

const FRAMEWORKS = ['CoreFoundation', 'CoreGraphics', 'IOKit', 'Security'] as const;

const HARDENING_FLAGS = ['-std=c++26', '-fno-exceptions', '-ftrap-function=abort', '-fstrict-flex-arrays=3', '-fstack-protector-strong'] as const;

const WARNING_FLAGS = ['-Weverything', '-Wno-c++98-compat-pedantic', '-Wno-pre-c23-compat', '-Wno-padded', '-Wno-switch-default', '-Wno-nullability-extension', '-Werror'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const CompileCommands = Schema.Struct({
    directory: Schema.String,
    file: Schema.String,
    arguments: Schema.Array(Schema.String),
}).pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeCompileCommands = Schema.encodeEffect(CompileCommands);

const exitFailure = (method: 'run' | 'capture', command: string, code: number) => PlatformError.systemError({ _tag: 'Unknown', module: 'codegen', method, syscall: command, description: `exited with code ${code}` });

const run = (command: string, args: readonly string[]) =>
    ChildProcessSpawner.ChildProcessSpawner.use((spawner) =>
        spawner.exitCode(ChildProcess.make(command, args, { stdout: 'inherit', stderr: 'inherit' })).pipe(
            Effect.filterOrFail(
                (code) => code === 0,
                (code) => exitFailure('run', command, code),
            ),
            Effect.asVoid,
        ),
    );

const capture = (command: string, args: readonly string[]) =>
    ChildProcessSpawner.ChildProcessSpawner.use((spawner) =>
        spawner.spawn(ChildProcess.make(command, args, { stderr: 'inherit' })).pipe(
            Effect.flatMap((handle) => Effect.all([handle.stdout.pipe(Stream.decodeText(), Stream.mkString), handle.exitCode], { concurrency: 'unbounded' })),
            Effect.filterOrFail(
                ([, code]) => code === 0,
                ([, code]) => exitFailure('capture', command, code),
            ),
            Effect.map(([output]) => output),
            Effect.scoped,
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

runMain(
    Effect.gen(function* () {
        const [fs, path, configuredRoot] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.String('NX_WORKSPACE_ROOT').pipe(Config.option, Effect.orDie)]);
        const workspace = Option.getOrElse(configuredRoot, () => path.resolve('../../../..'));
        const cache = path.join(workspace, '.cache');
        const artifacts = path.join(workspace, '.artifacts', 'darwin');
        yield* Effect.all([fs.makeDirectory(cache, { recursive: true }), fs.makeDirectory(artifacts, { recursive: true })], { concurrency: 'unbounded', discard: true });
        const scratch = yield* fs.makeTempDirectoryScoped({ directory: cache, prefix: 'darwin-sdk.' });
        const swiftpm = path.join(cache, 'swiftpm', '.build');
        const products = path.join(swiftpm, 'out', 'Products', 'Release');
        yield* run('swift', ['build', '--package-path', workspace, '--scratch-path', swiftpm, '--configuration', 'release', '--product', PRODUCT, '--force-resolved-versions', '--no-color-diagnostics', '--disable-index-store']);
        const [clangxx, sdkPath] = yield* Effect.all([capture('xcrun', ['--find', 'clang++']), capture('xcrun', ['--sdk', 'macosx', '--show-sdk-path'])], { concurrency: 'unbounded' }).pipe(Effect.map(([compiler, sysroot]) => [compiler.trim(), sysroot.trim()] as const));
        const headers = path.join(workspace, 'libs/swift/macos/DarwinExportsABI');
        const compileArgs = [...HARDENING_FLAGS, '-isysroot', sdkPath, `-I${headers}`, ...WARNING_FLAGS] as const;
        const binary = path.join(scratch, 'sdk');
        yield* run(clangxx, [...compileArgs, ...FRAMEWORKS.flatMap((name) => ['-framework', name]), `-L${products}`, `-l${PRODUCT}`, `-Wl,-rpath,${products}`, '-o', binary, 'sdk.cpp']);
        const sdkTs = path.join(scratch, 'sdk.ts');
        const dylib = `lib${PRODUCT}.dylib`;
        const stagedDylib = path.join(scratch, dylib);
        yield* fs.makeDirectory('include', { recursive: true });
        const stagedCompileCommands = path.join(scratch, 'compile_commands.json');
        const compileDb = yield* encodeCompileCommands([{ directory: path.resolve('.'), file: path.resolve('sdk.cpp'), arguments: [clangxx, ...compileArgs, 'sdk.cpp'] }]);
        yield* Effect.all([capture(binary, []).pipe(Effect.flatMap((output) => fs.writeFileString(sdkTs, output))), fs.writeFileString(stagedCompileCommands, `${compileDb}\n`), fs.copyFile(path.join(products, dylib), stagedDylib)], { concurrency: 'unbounded', discard: true });
        yield* Effect.all(
            [
                fs.rename(sdkTs, 'sdk.ts'),
                fs.rename(stagedDylib, dylib),
                fs.rename(stagedCompileCommands, path.join(artifacts, 'compile_commands.json')),
                fs.copyFile(path.join(headers, 'darwin_exports.h'), path.join('include', 'darwin_exports.h')),
                fs.copyFile(path.join(headers, 'module.modulemap'), path.join('include', 'module.modulemap')),
                fs.copyFile(path.join(headers, 'ABI.md'), path.join('include', 'ABI.md')),
            ],
            {
                concurrency: 'unbounded',
                discard: true,
            },
        );
    }).pipe(Effect.scoped, Effect.provide(layer)),
);
