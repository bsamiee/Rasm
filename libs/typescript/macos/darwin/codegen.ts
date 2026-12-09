import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Config, Effect, FileSystem, Option, Path, PlatformError, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PRODUCT = 'DocumentRecognition';

// --- [COMPOSITION] ---------------------------------------------------------------------

runMain(
    Effect.gen(function* () {
        const [fs, path, spawner, configuredRoot] = yield* Effect.all([FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner, Config.String('NX_WORKSPACE_ROOT').pipe(Config.option, Effect.orDie)]);
        const workspace = Option.getOrElse(configuredRoot, () => path.resolve('../../../..'));
        const cache = path.join(workspace, '.cache');
        yield* fs.makeDirectory(cache, { recursive: true });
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
        const products = (yield* capture('swift', ['build', '--package-path', workspace, '--configuration', 'release', '--show-bin-path'])).trim();
        const binary = path.join(scratch, 'sdk');
        yield* run('xcrun', [
            'clang++',
            '-std=c++2c',
            '-fno-exceptions',
            '-DOS_OBJECT_USE_OBJC=0',
            '-Wall',
            '-Wextra',
            '-Werror',
            '-framework',
            'CoreFoundation',
            '-framework',
            'CoreGraphics',
            '-framework',
            'Foundation',
            '-framework',
            'IOKit',
            '-framework',
            'Security',
            '-framework',
            'Vision',
            `-L${products}`,
            `-l${PRODUCT}`,
            `-Wl,-rpath,${products}`,
            '-o',
            binary,
            'sdk.mm',
        ]);
        const sdkTs = path.join(scratch, 'sdk.ts');
        const dylib = `lib${PRODUCT}.dylib`;
        const stagedDylib = path.join(scratch, dylib);
        yield* fs.writeFileString(sdkTs, yield* capture(binary, []));
        yield* fs.copyFile(path.join(products, dylib), stagedDylib);
        yield* Effect.all([fs.rename(sdkTs, 'sdk.ts'), fs.rename(stagedDylib, dylib)], { concurrency: 'unbounded', discard: true });
    }).pipe(Effect.scoped, Effect.provide(layer)),
);
