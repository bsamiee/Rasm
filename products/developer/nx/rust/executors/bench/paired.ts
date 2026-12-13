import { join } from 'node:path';
import type { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, Result, Schema, Stream, String } from 'effect';
import { Csv } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PAIRED_SAMPLES = 500;

// --- [MODELS] --------------------------------------------------------------------------

const Artifact = Schema.fromJsonString(Schema.Struct({ reason: Schema.Literal('compiler-artifact'), target: Schema.Struct({ kind: Schema.Array(Schema.String) }), executable: Schema.NonEmptyString }));
const Measurement = Schema.Tuple([Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), Schema.Finite.check(Schema.isGreaterThan(0))]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const build = (command: readonly [string, ...string[]], cwd: string) =>
    run([...command, '--no-run', '--message-format=json'], { cwd, stderr: 'inherit' }).pipe(
        Effect.flatMap(({ stdout }) =>
            Effect.fromOption(Array.findFirst(Array.getSomes(stdout.split('\n').map((line) => Schema.decodeOption(Artifact)(line))), ({ target }) => target.kind.includes('bench')).pipe(Option.map(({ executable }) => executable)), () => NxError.of({ _tag: 'Missing', expected: 'Cargo benchmark executable' }, cwd)),
        ),
    );

const names = (binary: string, cwd: string) => run([binary, 'list'], { cwd }).pipe(Effect.map(({ stdout }) => stdout.trim().split(/\r?\n/u).filter(String.isNonEmpty).toSorted()));

const entry = (name: string, samples: Array.NonEmptyReadonlyArray<number>): Suite['benchmarks'][number] => ({ name, metrics: { time: { samples, unit: 'ns', polarity: 'lower', budget: 'latency' } } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Paired = {
    capture: Effect.fnUntraced(function* (command: readonly [string, ...string[]], cwd: string, destination: string) {
        const fs = yield* FileSystem.FileSystem;
        yield* run(['git', 'status', '--porcelain'], { cwd }).pipe(
            Effect.filterOrFail(
                ({ stdout }) => String.isEmpty(stdout.trim()),
                () => NxError.of({ _tag: 'Refused', detail: 'paired baseline must be compiled from a clean committed workspace' }, cwd),
            ),
        );
        yield* fs.copyFile(yield* build(command, cwd), destination);
    }),
    run: Effect.fnUntraced(function* ({ command, cwd, folder, baseline }: { readonly command: readonly [string, ...string[]]; readonly cwd: string; readonly folder: string; readonly baseline: string }) {
        const fs = yield* FileSystem.FileSystem;
        const candidate = yield* build(command, cwd);
        const [priorNames, candidateNames] = yield* Effect.all([names(baseline, cwd), names(candidate, cwd)]);
        const missing = Array.difference(priorNames, candidateNames);
        yield* Option.liftPredicate(missing, Array.isReadonlyArrayNonEmpty<string>).pipe(
            Option.map((findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'paired baseline benchmark coverage dropped', findings }, candidate))),
            Effect.transposeOption,
        );
        const comparable = Array.intersection(priorNames, candidateNames);
        const files = comparable.map((name) => ({ name, file: join(folder, `${name.replaceAll('/', '-')}.csv`) }));
        yield* Array.isReadonlyArrayNonEmpty(files) && new Set(files.map(({ file }) => file)).size === files.length
            ? Effect.void
            : Effect.fail(NxError.of({ _tag: 'Refused', detail: 'no paired comparisons or colliding Tango CSV file names' }, candidate));
        const outcome = yield* run([candidate, 'compare', baseline, '--fail-fast', '--noise-threshold', '1.0', '--samples', globalThis.String(PAIRED_SAMPLES), '--dump', folder], { cwd, stdout: 'inherit', stderr: 'inherit' }).pipe(Effect.result);
        const reports = yield* Effect.forEach(files, ({ name, file }) =>
            fs.readFileString(file).pipe(
                Effect.flatMap((raw) => Stream.make(raw).pipe(Stream.pipeThroughChannel(Csv.decodeSchemaString(Measurement)()), Stream.runCollect)),
                Effect.filterOrFail(
                    ({ length }) => length === PAIRED_SAMPLES,
                    ({ length }) => NxError.of({ _tag: 'Mismatch', field: 'paired sample count', expected: globalThis.String(PAIRED_SAMPLES), actual: globalThis.String(length) }, file),
                ),
                Effect.flatMap((rows) =>
                    Array.match(rows, {
                        onEmpty: () => Effect.fail(NxError.of({ _tag: 'Missing', expected: 'paired timing samples' }, file)),
                        onNonEmpty: (values) =>
                            Effect.succeed([
                                entry(
                                    name,
                                    Array.map(values, ([old, , iters]) => old / iters),
                                ),
                                entry(
                                    name,
                                    Array.map(values, ([, next, iters]) => next / iters),
                                ),
                            ] as const),
                    }),
                ),
                Effect.asSome,
                Effect.catchReason('PlatformError', 'NotFound', () => (Result.isFailure(outcome) ? Effect.succeedNone : Effect.fail(NxError.of({ _tag: 'Missing', expected: file }, candidate)))),
            ),
        );
        const completed = Array.getSomes(reports);
        yield* Array.isReadonlyArrayEmpty(completed) ? Effect.fromResult(outcome) : Effect.void;
        return { baseline: completed.map(([old]) => old), candidate: completed.map(([, next]) => next), outcome };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paired };
