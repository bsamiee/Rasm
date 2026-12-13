import { join } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { run } from '@rasm/process/child/run';
import { Effect, FileSystem } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const mergeBaseWorktree = Effect.fnUntraced(function* (root: string, ref: string) {
    const fs = yield* FileSystem.FileSystem;
    const step = (argv: readonly [string, ...string[]], cwd: string) => run(argv, { cwd }).pipe(Effect.mapError(NxError.from({ _tag: 'Refused', detail: `${argv.join(' ')} failed` }, cwd)));
    const sha = (yield* step(['git', 'merge-base', 'HEAD', ref], root)).stdout.trim();
    const at = join(root, '.cache/bench', sha);
    yield* (yield* fs.exists(join(at, '.git'))) ? Effect.void : step(['git', 'worktree', 'add', '--force', '--detach', at, sha], root);
    yield* (yield* fs.exists(join(at, 'node_modules'))) ? Effect.void : step(['pnpm', 'install', '--frozen-lockfile', '--offline'], at);
    return at;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { mergeBaseWorktree };
