import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { install } from '@rasm/nx/delivery/install';
import { run } from '@rasm/process/child/run';
import { Effect, FileSystem, Path, Schema, Stdio } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeArguments = Schema.decodeUnknownEffect(Schema.Tuple([Schema.NonEmptyString]));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

runMain(
    Effect.gen(function* () {
        const [fs, path, [release]] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Stdio.Stdio.use(({ args }) => Effect.flatMap(args, decodeArguments))]);
        const sdk = yield* fs.makeTempDirectoryScoped();
        const library = path.join(sdk, path.basename(release));
        yield* run(['strip', '-x', '-o', library, release]);
        yield* run(['codesign', '--force', '--sign', '-', library]);
        yield* install([[sdk, 'sdk']]);
    }).pipe(Effect.scoped, Effect.provide(layer)),
);
