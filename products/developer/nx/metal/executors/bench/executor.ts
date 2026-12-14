import { resolve } from 'node:path';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, Iterable, Schema, String } from 'effect';
import { ShaderCode } from '#/shader-code';

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = executor(
    Schema.Struct({
        productsDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root containing compiled *.bundle/**/*.metallib shader libraries' }),
        outputDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Directory relative to the workspace root receiving measured Suite JSON artifacts' }),
        dryRun: executor.dryRun,
        ...BenchGate.options({ alpha: 0.01, minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01, noiseFloorNs: 50, tailRatio: 0.1, allocTolerance: 0.01 }),
    }).annotate({ description: 'Measures compiled Metal pipeline binary sizes via metal-tt and metal-objdump and gates regressions' }),
    function* ({ productsDir, outputDir, dryRun, __unparsed__: words, ...gating }, { root, project }) {
        yield* dryRun ? Cause.done(`would measure Metal pipeline binary sizes in ${productsDir}`) : Effect.void;
        yield* Effect.flatMap(
            ShaderCode.instrumentation,
            Array.match({
                onEmpty: () => Effect.void,
                onNonEmpty: (findings) => Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'Metal validation, capture, or HUD variables distort a measured run', findings }, project.name)),
            }),
        );
        const [gpu, toolchain] = yield* Effect.all(
            [ShaderCode.gpuIdentity, run(['xcrun', '--sdk', 'macosx', 'metal', '--version'], { cwd: root }).pipe(Effect.flatMap(({ stdout }) => Effect.fromOption(Iterable.head(String.linesIterator(stdout.trim())), () => BenchmarkError.of({ _tag: 'Missing', expected: 'Metal compiler version' }, project.name))))],
            { concurrency: 'unbounded' },
        );
        const suites = yield* ShaderCode.measure(resolve(root, productsDir));
        yield* Array.match(suites, {
            onEmpty: () => Effect.fail(BenchmarkError.of({ _tag: 'Missing', expected: 'compiled Metal pipeline libraries', searched: [resolve(root, productsDir)] }, project.name)),
            onNonEmpty: (measured) =>
                Effect.forEach(
                    measured,
                    (suite) =>
                        BenchGate.open({
                            root,
                            project: project.data.root,
                            ecosystem: 'metal',
                            suite: suite.suite,
                            gpu,
                            toolchain,
                            words,
                            ...(outputDir !== undefined && { artifact: resolve(root, outputDir, `${suite.suite}.json`) }),
                            ...gating,
                        }).pipe(Effect.flatMap((gate) => gate.check(suite))),
                    { discard: true },
                ),
        });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
