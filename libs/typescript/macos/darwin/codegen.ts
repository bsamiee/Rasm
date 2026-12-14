import { env } from 'node:process';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Config, Effect, FileSystem, Function, Option, Path, PlatformError, Record, Schema, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PRODUCT = 'DarwinExports';

const FRAMEWORKS = ['CoreFoundation', 'CoreGraphics', 'IOKit', 'Security'] as const;

const HARDENING_FLAGS = ['-std=c++26', '-fno-exceptions', '-ftrap-function=abort', '-fstrict-flex-arrays=3', '-fstack-protector-strong'] as const;

const WARNING_FLAGS = ['-Weverything', '-Wno-c++98-compat-pedantic', '-Wno-pre-c23-compat', '-Wno-padded', '-Wno-switch-default', '-Wno-nullability-extension', '-Werror'] as const;

const STRIPPED_TOOLCHAIN_ENV = new Set(['CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'CPATH', 'CPLUS_INCLUDE_PATH', 'SDKROOT']);

const ABI_FILES = ['darwin_exports.h', 'module.modulemap', 'ABI.md'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const CompileCommands = Schema.Struct({
    directory: Schema.String,
    file: Schema.String,
    arguments: Schema.Array(Schema.String),
}).pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeCompileCommands = Schema.encodeEffect(CompileCommands);

const sanitizedEnv = () =>
    Record.map(
        Record.filter(env, (_, name) => STRIPPED_TOOLCHAIN_ENV.has(name)),
        Function.constUndefined,
    );

const exitFailure = (method: 'run' | 'capture', command: string, code: number) => PlatformError.systemError({ _tag: 'Unknown', module: 'codegen', method, syscall: command, description: `exited with code ${code}` });

const run = (command: string, args: readonly string[]) =>
    ChildProcessSpawner.ChildProcessSpawner.use((spawner) =>
        spawner.exitCode(ChildProcess.make(command, args, { env: sanitizedEnv(), extendEnv: true, stdout: 'inherit', stderr: 'inherit' })).pipe(
            Effect.filterOrFail(
                (code) => code === 0,
                (code) => exitFailure('run', command, code),
            ),
            Effect.asVoid,
        ),
    );

const capture = (command: string, args: readonly string[]) =>
    ChildProcessSpawner.ChildProcessSpawner.use((spawner) =>
        spawner.spawn(ChildProcess.make(command, args, { env: sanitizedEnv(), extendEnv: true, stderr: 'inherit' })).pipe(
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
        const [fs, path, configuredRoot, configuredCache] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.NonEmptyString('NX_WORKSPACE_ROOT').pipe(Config.option, Effect.orDie), Config.NonEmptyString('CACHE_DIR').pipe(Config.withDefault('.cache'), Effect.orDie)]);
        const workspace = Option.getOrElse(configuredRoot, () => path.resolve('../../../..'));
        const cache = path.resolve(workspace, configuredCache);
        const artifacts = path.join(workspace, '.artifacts', 'darwin');
        yield* Effect.all([fs.makeDirectory(cache, { recursive: true }), fs.makeDirectory(artifacts, { recursive: true })], { concurrency: 'unbounded', discard: true });
        const scratch = yield* fs.makeTempDirectoryScoped({ directory: cache, prefix: 'darwin-sdk.' });
        const packageDir = path.join(workspace, 'libs/swift/macos/DarwinExports');
        const swiftpm = path.join(cache, 'swiftpm', 'libs/swift/macos/DarwinExports', '.build');
        const buildCache = path.join(cache, 'xcode', 'CAS');
        const products = path.join(swiftpm, 'out', 'Products', 'Release');
        yield* fs.makeDirectory(path.dirname(swiftpm), { recursive: true });
        const [swiftBuildHelp, clangxx, sdkPath] = yield* Effect.all([capture('swift', ['build', '--help']).pipe(Effect.orElseSucceed(() => '')), capture('xcrun', ['--sdk', 'macosx', '--find', 'clang++']), capture('xcrun', ['--sdk', 'macosx', '--show-sdk-path'])], { concurrency: 'unbounded' }).pipe(
            Effect.map(([help, compiler, sysroot]) => [help, compiler.trim(), sysroot.trim()] as const),
        );
        const buildCacheFlags = swiftBuildHelp.includes('--enable-build-caching') ? (['--enable-build-caching', '--build-cache-path', buildCache, '--build-cache-size-limit', '4G', '--enable-build-cache-prefix-mapping'] as const) : ([] as const);
        yield* run('/usr/bin/lockf', ['-k', `${swiftpm}.lock`, 'swift', 'build', '--package-path', packageDir, '--scratch-path', swiftpm, '--configuration', 'release', '--product', PRODUCT, ...buildCacheFlags, '--explicit-target-dependency-import-check', 'error', '--no-color-diagnostics', '--disable-index-store']);
        const headers = path.join(workspace, 'libs/swift/macos/DarwinExportsABI');
        const compileArgs = [...HARDENING_FLAGS, '-isysroot', sdkPath, `-I${headers}`, ...WARNING_FLAGS] as const;
        const binary = path.join(scratch, 'sdk');
        yield* run(clangxx, [...compileArgs, ...FRAMEWORKS.flatMap((name) => ['-framework', name]), `-L${products}`, `-l${PRODUCT}`, `-Wl,-rpath,${products}`, '-o', binary, 'sdk.cpp']);
        const sdkTs = path.join(scratch, 'sdk.ts');
        const dylib = `lib${PRODUCT}.dylib`;
        const stagedDylib = path.join(scratch, dylib);
        const stagedInclude = path.join(scratch, 'include');
        const previousInclude = path.join(scratch, 'include.previous');
        const stagedCompileCommands = path.join(scratch, 'compile_commands.json');
        const compileDb = yield* encodeCompileCommands([{ directory: path.resolve('.'), file: path.resolve('sdk.cpp'), arguments: [clangxx, ...compileArgs, 'sdk.cpp'] }]);
        yield* fs.makeDirectory(stagedInclude, { recursive: true });
        yield* Effect.all(
            [
                capture(binary, []).pipe(Effect.flatMap((output) => fs.writeFileString(sdkTs, output))),
                fs.writeFileString(stagedCompileCommands, `${compileDb}\n`),
                fs.copyFile(path.join(products, dylib), stagedDylib).pipe(Effect.andThen(run('strip', ['-x', stagedDylib])), Effect.andThen(run('codesign', ['--force', '--sign', '-', stagedDylib]))),
                ...ABI_FILES.map((file) => fs.copyFile(path.join(headers, file), path.join(stagedInclude, file))),
            ],
            { concurrency: 'unbounded', discard: true },
        );
        const movedInclude = yield* fs.rename('include', previousInclude).pipe(
            Effect.as(true),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
        );
        yield* Effect.all([fs.rename(sdkTs, 'sdk.ts'), fs.rename(stagedDylib, dylib), fs.rename(stagedCompileCommands, path.join(artifacts, 'compile_commands.json')), fs.rename(stagedInclude, 'include')], {
            concurrency: 'unbounded',
            discard: true,
        }).pipe(Effect.onError(() => (movedInclude ? fs.rename(previousInclude, 'include').pipe(Effect.ignore) : Effect.void)));
    }).pipe(Effect.scoped, Effect.provide(layer)),
);
