import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/child/run';
import { Config, Effect, FileSystem, Path, Record, Schema, String } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PRODUCT = 'DarwinExports';

const FRAMEWORKS = ['CoreFoundation', 'CoreGraphics', 'IOKit', 'Security'] as const;

const HARDENING_FLAGS = ['-std=c++26', '-fno-exceptions', '-ftrap-function=abort', '-fstrict-flex-arrays=3', '-fstack-protector-strong'] as const;

const WARNING_FLAGS = ['-Weverything', '-Wno-c++98-compat-pedantic', '-Wno-pre-c23-compat', '-Wno-padded', '-Wno-switch-default', '-Wno-nullability-extension', '-Werror'] as const;

const SANITIZED = { env: Record.fromIterableWith(['CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'CPATH', 'CPLUS_INCLUDE_PATH', 'SDKROOT'], (name) => [name, undefined] as const) };

const INHERITED = { ...SANITIZED, stdout: 'inherit', stderr: 'inherit' } as const;

const ABI_FILES = ['darwin_exports.h', 'module.modulemap', 'ABI.md'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const CompileCommands = Schema.Struct({ directory: Schema.String, file: Schema.String, arguments: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeCompileCommands = Schema.encodeEffect(CompileCommands);

const xcrun = (args: readonly string[]) => run(['xcrun', '--sdk', 'macosx', ...args], SANITIZED).pipe(Effect.map((ran) => String.trim(ran.stdout)));

// --- [COMPOSITION] ---------------------------------------------------------------------

runMain(
    Effect.gen(function* () {
        const [fs, path, workspace, cache, artifactsRoot] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.NonEmptyString('NX_WORKSPACE_ROOT'), Config.NonEmptyString('CACHE_DIR'), Config.NonEmptyString('ARTIFACTS_DIR')]).pipe(Effect.orDie);
        const artifacts = path.join(artifactsRoot, 'darwin');
        const staging = path.join(cache, 'darwin');
        const packageDir = path.join(workspace, 'libs/swift/macos/DarwinExports');
        const swiftpm = path.join(cache, 'swiftpm', 'libs/swift/macos/DarwinExports', '.build');
        const products = path.join(swiftpm, 'out', 'Products', 'Release');
        yield* Effect.forEach([staging, artifacts, path.dirname(swiftpm)], (folder) => fs.makeDirectory(folder, { recursive: true }), { concurrency: 'unbounded', discard: true });
        const scratch = yield* fs.makeTempDirectoryScoped({ directory: staging, prefix: 'sdk.' });
        const { clangxx, sdkPath } = yield* Effect.all({ clangxx: xcrun(['--find', 'clang++']), sdkPath: xcrun(['--show-sdk-path']) }, { concurrency: 'unbounded' });
        yield* run(['/usr/bin/lockf', '-k', `${swiftpm}.lock`, 'swift', 'build', '--package-path', packageDir, '--scratch-path', swiftpm, '--configuration', 'release', '--product', PRODUCT, '--explicit-target-dependency-import-check', 'error', '--no-color-diagnostics', '--disable-index-store'], INHERITED);
        const headers = path.join(workspace, 'libs/swift/macos/DarwinExportsABI');
        const compileArgs = [...HARDENING_FLAGS, '-isysroot', sdkPath, `-I${headers}`, ...WARNING_FLAGS] as const;
        const binary = path.join(scratch, 'sdk');
        yield* run([clangxx, ...compileArgs, ...FRAMEWORKS.flatMap((name) => ['-framework', name]), `-L${products}`, `-l${PRODUCT}`, `-Wl,-rpath,${products}`, '-o', binary, 'sdk.cpp'], INHERITED);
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
                run([binary], SANITIZED).pipe(Effect.flatMap((ran) => fs.writeFileString(sdkTs, ran.stdout))),
                fs.writeFileString(stagedCompileCommands, `${compileDb}\n`),
                fs.copyFile(path.join(products, dylib), stagedDylib).pipe(Effect.andThen(run(['strip', '-x', stagedDylib], INHERITED)), Effect.andThen(run(['codesign', '--force', '--sign', '-', stagedDylib], INHERITED))),
                ...ABI_FILES.map((file) => fs.copyFile(path.join(headers, file), path.join(stagedInclude, file))),
            ],
            { concurrency: 'unbounded', discard: true },
        );
        const movedInclude = yield* fs.rename('include', previousInclude).pipe(
            Effect.as(true),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
        );
        yield* Effect.all([fs.rename(sdkTs, 'sdk.ts'), fs.rename(stagedDylib, dylib), fs.rename(stagedCompileCommands, path.join(artifacts, 'compile_commands.json')), fs.rename(stagedInclude, 'include')], { concurrency: 'unbounded', discard: true }).pipe(
            Effect.onError(() => (movedInclude ? fs.rename(previousInclude, 'include').pipe(Effect.ignore) : Effect.void)),
        );
    }).pipe(Effect.scoped, Effect.provide(layer)),
);
