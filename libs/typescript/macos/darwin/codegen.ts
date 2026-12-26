import { basename, dirname, join } from 'node:path';
import { runProcess } from '@rasm/process/run';
import { Effect, FileSystem } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const native = Effect.fnUntraced(function* ({ library }: { readonly library: string }, stage: string) {
    const fs = yield* FileSystem.FileSystem;
    const stripped = join(stage, 'native', basename(library));
    yield* fs.makeDirectory(dirname(stripped));
    yield* runProcess(['strip', '-x', '-o', stripped, library]);
    yield* runProcess(['codesign', '--force', '--sign', '-', stripped]);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default { native: { sources: { library: { project: 'DarwinExports', target: 'build', output: 'libDarwinExports.dylib' } }, make: native } };
