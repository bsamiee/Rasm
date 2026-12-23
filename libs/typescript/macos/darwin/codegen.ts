import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { install } from '@rasm/nx/delivery/install';
import { run } from '@rasm/process/child/run';
import { Effect, FileSystem, Path, Record, Schema, Stdio } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const FRAMEWORKS = ['CoreFoundation', 'CoreGraphics', 'IOKit', 'Security'] as const;
const SANITIZED = { env: Record.fromIterableWith(['CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'CPATH', 'CPLUS_INCLUDE_PATH', 'SDKROOT'], (name) => [name, undefined] as const) };
const INHERITED = { ...SANITIZED, stdout: 'inherit', stderr: 'inherit' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeArguments = Schema.decodeUnknownEffect(Schema.Tuple([Schema.NonEmptyString]));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

runMain(
    Effect.gen(function* () {
        const [fs, path, [release]] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Stdio.Stdio.use(({ args }) => Effect.flatMap(args, decodeArguments))]);
        const scratch = yield* fs.makeTempDirectoryScoped();
        const probe = path.join(scratch, 'probe');
        const sdk = path.join(scratch, 'sdk');
        const library = path.join(sdk, path.basename(release));
        yield* fs.makeDirectory(sdk);
        yield* run(['xcrun', '--sdk', 'macosx', 'clang++', '@compile_flags.txt', ...FRAMEWORKS.flatMap((name) => ['-framework', name]), release, `-Wl,-rpath,${path.dirname(release)}`, '-o', probe, 'sdk.cpp'], INHERITED);
        const { stdout } = yield* run([probe], SANITIZED);
        yield* fs.writeFileString(path.join(sdk, 'bindings.ts'), stdout);
        yield* fs.copyFile(release, library);
        yield* run(['strip', '-x', library], INHERITED);
        yield* run(['codesign', '--force', '--sign', '-', library], INHERITED);
        yield* install([[sdk, 'sdk']]);
    }).pipe(Effect.scoped, Effect.provide(layer)),
);
