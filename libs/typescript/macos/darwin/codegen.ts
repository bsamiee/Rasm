import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/child/run';
import { Config, Effect, FileSystem, Path, Record, Schema, String, Unify } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FRAMEWORKS = ['CoreFoundation', 'CoreGraphics', 'IOKit', 'Security'] as const;
const HARDENING_FLAGS = ['-std=c++26', '-fno-exceptions', '-ftrap-function=abort', '-fstrict-flex-arrays=3', '-fstack-protector-strong'] as const;
const WARNING_FLAGS = ['-Weverything', '-Wno-c++98-compat-pedantic', '-Wno-pre-c23-compat', '-Wno-padded', '-Wno-switch-default', '-Wno-nullability-extension', '-Werror'] as const;
const SANITIZED = { env: Record.fromIterableWith(['CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'CPATH', 'CPLUS_INCLUDE_PATH', 'SDKROOT'], (name) => [name, undefined] as const) };
const INHERITED = { ...SANITIZED, stdout: 'inherit', stderr: 'inherit' } as const;
const ABI_FILES = ['darwin_exports.h', 'module.modulemap', 'ABI.md'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const encodeCompileCommands = Schema.encodeEffect(Schema.Struct({ directory: Schema.String, file: Schema.String, arguments: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.fromJsonString));

// --- [OPERATIONS] ----------------------------------------------------------------------

const xcrun = (args: readonly string[]) => run(['xcrun', '--sdk', 'macosx', ...args], SANITIZED).pipe(Effect.map((ran) => String.trim(ran.stdout)));

// --- [COMPOSITION] ---------------------------------------------------------------------

runMain(
    Effect.gen(function* () {
        const [fs, path, workspace, cache, artifactsRoot] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.NonEmptyString('NX_WORKSPACE_ROOT'), Config.NonEmptyString('CACHE_DIR'), Config.NonEmptyString('ARTIFACTS_DIR')]).pipe(Effect.orDie);
        const artifacts = path.join(artifactsRoot, 'darwin');
        const staging = path.join(cache, 'darwin');
        const packageRoot = path.join(workspace, 'libs/swift/macos/DarwinExports');
        const product = path.basename(packageRoot);
        const products = path.join(cache, 'swiftpm', path.relative(workspace, packageRoot), '.build', 'out', 'Products', 'Release');
        yield* Effect.forEach([staging, artifacts], (folder) => fs.makeDirectory(folder, { recursive: true }), { concurrency: 'unbounded', discard: true });
        const scratch = yield* fs.makeTempDirectoryScoped({ directory: staging, prefix: 'sdk.' });
        const { clangxx, sdkPath } = yield* Effect.all({ clangxx: xcrun(['--find', 'clang++']), sdkPath: xcrun(['--show-sdk-path']) }, { concurrency: 'unbounded' });
        const headers = path.join(packageRoot, 'include');
        const compiler = [clangxx, ...HARDENING_FLAGS, '-isysroot', sdkPath, `-I${headers}`, ...WARNING_FLAGS] as const;
        const binary = path.join(scratch, 'sdk');
        const source = path.resolve('sdk.cpp');
        yield* run([...compiler, ...FRAMEWORKS.flatMap((name) => ['-framework', name]), `-L${products}`, `-l${product}`, `-Wl,-rpath,${products}`, '-o', binary, path.basename(source)], INHERITED);
        const dylib = `lib${product}.dylib`;
        const outputs = {
            'sdk.ts': (at: string) => run([binary], SANITIZED).pipe(Effect.flatMap(({ stdout }) => fs.writeFileString(at, stdout))),
            [path.join(artifacts, 'compile_commands.json')]: (at: string) => encodeCompileCommands([{ directory: path.dirname(source), file: source, arguments: [...compiler, path.basename(source)] }]).pipe(Effect.flatMap((json) => fs.writeFileString(at, `${json}\n`))),
            [dylib]: (at: string) => fs.copyFile(path.join(products, dylib), at).pipe(Effect.andThen(run(['strip', '-x', at], INHERITED)), Effect.andThen(run(['codesign', '--force', '--sign', '-', at], INHERITED))),
            include: (at: string) => fs.makeDirectory(at).pipe(Effect.andThen(Effect.forEach(ABI_FILES, (file) => fs.copyFile(path.join(headers, file), path.join(at, file)), { concurrency: 'unbounded', discard: true }))),
        };
        const staged = Record.collect(outputs, (file, write) => {
            const at = path.join(scratch, path.basename(file));
            return { publish: fs.rename(at, file), stage: Unify.unify(write(at)) };
        });
        yield* Effect.forEach(staged, ({ stage }) => stage, { concurrency: 'unbounded', discard: true });
        const previous = path.join(scratch, 'include.previous');
        const moved = yield* fs.rename('include', previous).pipe(
            Effect.as(true),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
        );
        yield* Effect.forEach(staged, ({ publish }) => publish, { concurrency: 'unbounded', discard: true }).pipe(Effect.onError(() => (moved ? fs.rename(previous, 'include').pipe(Effect.ignore) : Effect.void)));
    }).pipe(Effect.scoped, Effect.provide(layer)),
);
