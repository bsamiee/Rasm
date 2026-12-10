import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Config, Effect, FileSystem, Option, Path, PlatformError, Schema, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PRODUCT = 'DarwinExports';

// --- [MODELS] --------------------------------------------------------------------------

const CompileCommands = Schema.Struct({
    directory: Schema.String,
    file: Schema.String,
    arguments: Schema.Array(Schema.String),
}).pipe(Schema.Array, Schema.fromJsonString);

// --- [COMPOSITION] ---------------------------------------------------------------------

runMain(
    Effect.gen(function* () {
        const [fs, path, spawner, configuredRoot] = yield* Effect.all([FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner, Config.String('NX_WORKSPACE_ROOT').pipe(Config.option, Effect.orDie)]);
        const workspace = Option.getOrElse(configuredRoot, () => path.resolve('../../../..'));
        const cache = path.join(workspace, '.cache');
        const artifacts = path.join(workspace, '.artifacts', 'darwin');
        yield* Effect.all([fs.makeDirectory(cache, { recursive: true }), fs.makeDirectory(artifacts, { recursive: true })], { concurrency: 'unbounded', discard: true });
        const scratch = yield* fs.makeTempDirectoryScoped({ directory: cache, prefix: 'darwin-sdk.' });
        const run = (command: string, args: readonly string[]) =>
            spawner.exitCode(ChildProcess.make(command, args, { stdout: 'inherit', stderr: 'inherit' })).pipe(
                Effect.filterOrFail(
                    (code) => code === 0,
                    (code) => PlatformError.systemError({ _tag: 'Unknown', module: 'codegen', method: 'run', syscall: command, description: `exited with code ${code}` }),
                ),
                Effect.asVoid,
            );
        const capture = (command: string, args: readonly string[]) =>
            spawner.spawn(ChildProcess.make(command, args, { stderr: 'inherit' })).pipe(
                Effect.flatMap((handle) => Effect.all([handle.stdout.pipe(Stream.decodeText(), Stream.mkString), handle.exitCode], { concurrency: 'unbounded' })),
                Effect.flatMap(([output, code]) => (code === 0 ? Effect.succeed(output) : Effect.fail(PlatformError.systemError({ _tag: 'Unknown', module: 'codegen', method: 'capture', syscall: command, description: `exited with code ${code}` })))),
                Effect.scoped,
            );
        yield* run('swift', ['build', '--package-path', workspace, '--configuration', 'release', '--product', PRODUCT, '--force-resolved-versions', '--disable-index-store']);
        const [products, clangxx, sdkPath] = yield* Effect.all([capture('swift', ['build', '--package-path', workspace, '--configuration', 'release', '--show-bin-path']), capture('xcrun', ['--find', 'clang++']), capture('xcrun', ['--sdk', 'macosx', '--show-sdk-path'])], {
            concurrency: 'unbounded',
        }).pipe(Effect.map(([bin, compiler, sysroot]) => [bin.trim(), compiler.trim(), sysroot.trim()] as const));
        const compileArgs = ['-std=c++2c', '-fno-exceptions', '-isysroot', sdkPath, `-I${path.join(workspace, 'libs/swift/macos/DarwinExportsABI/include')}`, '-Wall', '-Wextra', '-Werror'] as const;
        const binary = path.join(scratch, 'sdk');
        yield* run(clangxx, [...compileArgs, '-framework', 'CoreFoundation', '-framework', 'CoreGraphics', '-framework', 'IOKit', '-framework', 'Security', `-L${products}`, `-l${PRODUCT}`, `-Wl,-rpath,${products}`, '-o', binary, 'sdk.cpp']);
        const sdkTs = path.join(scratch, 'sdk.ts');
        const dylib = `lib${PRODUCT}.dylib`;
        const stagedDylib = path.join(scratch, dylib);
        const stagedCompileCommands = path.join(scratch, 'compile_commands.json');
        const compileDb = yield* Schema.encodeEffect(CompileCommands)([{ directory: path.resolve('.'), file: path.resolve('sdk.cpp'), arguments: [clangxx, ...compileArgs, 'sdk.cpp'] }]);
        yield* Effect.all([fs.writeFileString(sdkTs, yield* capture(binary, [])), fs.writeFileString(stagedCompileCommands, `${compileDb}\n`), fs.copyFile(path.join(products, dylib), stagedDylib)], {
            concurrency: 'unbounded',
            discard: true,
        });
        yield* Effect.all([fs.rename(sdkTs, 'sdk.ts'), fs.rename(stagedDylib, dylib), fs.rename(stagedCompileCommands, path.join(artifacts, 'compile_commands.json'))], { concurrency: 'unbounded', discard: true });
    }).pipe(Effect.scoped, Effect.provide(layer)),
);
