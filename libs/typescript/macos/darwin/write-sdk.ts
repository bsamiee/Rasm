import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { runProcess } from '@rasm/process/run';
import { Effect, FileSystem, Path, Record } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const FILE = 'sdk.ts';
const FRAMEWORKS = ['CoreFoundation', 'CoreGraphics', 'IOKit', 'Security'] as const;
const SANITIZED = { env: Record.fromIterableWith(['CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'CPATH', 'CPLUS_INCLUDE_PATH', 'SDKROOT'], (name) => [name, undefined] as const) };

// --- [ENTRY_POINTS] --------------------------------------------------------------------

runMain(
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const probe = yield* Path.Path.use((path) => Effect.map(fs.makeTempDirectoryScoped(), (scratch) => path.join(scratch, 'probe')));
        yield* runProcess(['xcrun', '--sdk', 'macosx', 'clang++', '@compile_flags.txt', ...FRAMEWORKS.flatMap((name) => ['-framework', name]), '-o', probe, 'sdk.cpp'], { ...SANITIZED, stdout: 'inherit', stderr: 'inherit' });
        const printed = yield* runProcess([probe], SANITIZED);
        yield* fs.writeFile(FILE, printed.stdoutBytes);
        yield* runProcess(['hk', 'check', FILE]);
    }).pipe(Effect.scoped, Effect.provide(layer)),
);
