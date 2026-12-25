import { basename, dirname, join } from 'node:path';
import { runProcess } from '@rasm/process/run';
import { Effect, FileSystem } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const extractCorpus = Effect.fn('extractCorpus')(function* (folder: string, commit: string) {
    const fs = yield* FileSystem.FileSystem;
    const directory = join(dirname(folder), '.cache');
    yield* fs.makeDirectory(directory, { recursive: true });
    const root = yield* fs.makeTempDirectoryScoped({ directory, prefix: 'corpus-' });
    yield* runProcess(ChildProcess.pipeTo(ChildProcess.make('git', ['archive', commit, basename(folder)], { cwd: dirname(folder) }), ChildProcess.make('tar', ['--extract', `--directory=${root}`])));
    return join(root, basename(folder));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { extractCorpus };
