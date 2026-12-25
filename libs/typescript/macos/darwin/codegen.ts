import { basename, dirname, join } from 'node:path';
import { runProcess } from '@rasm/process/run';
import { Effect, FileSystem, Record } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const native = Effect.fnUntraced(function* ({ headers, library }: Readonly<Record<'headers' | 'library', string>>, stage: string) {
    const fs = yield* FileSystem.FileSystem;
    const stripped = join(stage, 'native', basename(library));
    yield* fs.makeDirectory(dirname(stripped));
    yield* runProcess(['strip', '-x', '-o', stripped, library]);
    yield* runProcess(['codesign', '--force', '--sign', '-', stripped]);
    const included = yield* Effect.flatMap(
        fs.glob('*.{h,modulemap}', { root: headers }),
        Effect.forEach((name) => Effect.map(fs.readFile(join(headers, name)), (bytes) => [`include/${name}`, bytes] as const)),
    );
    return Record.fromEntries(included);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default { native: { sources: { headers: { project: 'DarwinExportsABI' }, library: { project: 'DarwinExports', target: 'build', output: 'libDarwinExports.dylib' } }, make: native } };
