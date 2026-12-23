import { run } from '@rasm/process/child/run';
import { Effect, FileSystem, Path } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const realize = Effect.fn('realize')(function* (attribute: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const link = path.join(yield* fs.makeTempDirectoryScoped(), attribute);
    yield* run(['nix', 'build', '--no-update-lock-file', '--out-link', link, `.#${attribute}`], { stdout: 'inherit', stderr: 'inherit' });
    return yield* fs.realPath(link);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { realize };
