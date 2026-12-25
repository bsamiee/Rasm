import { resolve } from 'node:path';
import { execPath } from 'node:process';
import { checkOutMergeBase } from '@rasm/nx/check-out-merge-base';
import { executor } from '@rasm/nx/executor';
import { runProcess } from '@rasm/process/run';
import { Effect, Schema } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const benchExecutor = executor(
    Schema.Struct({
        cwd: executor.cwd,
        entry: Schema.NonEmptyString.annotate({ description: 'Benchmark harness Node runs, relative to cwd, taking the checkout to compare with as --base and a profile as --mode' }),
        mode: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Profile each suite runs under once, in place of a comparison' }),
        ...checkOutMergeBase.options,
    }).annotate({ description: 'Runs a benchmark harness against a checkout of the merge base, or alone under one of its profiles' }),
    function* ({ cwd, entry, mode, base, __unparsed__ }, context) {
        const selection = mode === undefined ? `--base=${(yield* checkOutMergeBase(context, { base })).base.root}` : `--mode=${mode}`;
        yield* Effect.asVoid(runProcess([execPath, entry, selection, ...__unparsed__], { cwd: resolve(context.root, cwd), stdout: 'inherit', stderr: 'inherit' }));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchExecutor };
