import { join, resolve } from 'node:path';
import process from 'node:process';
import { checkOutMergeBase } from '@rasm/nx/check-out-merge-base';
import { executor } from '@rasm/nx/executor';
import type { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, type Cause, Effect, FileSystem, Record, Schema, Struct, UndefinedOr } from 'effect';
import { Comparison } from '#/comparison';
import { BenchmarkError } from '#/errors';
import { Thresholds } from '#/thresholds';

// --- [VALUES] --------------------------------------------------------------------------

const ENDING = '.bench.json';
const METAL_DIAGNOSTICS = ['MTL_DEBUG_LAYER', 'MTL_SHADER_VALIDATION', 'MTL_CAPTURE_ENABLED', 'MTL_HUD_ENABLED'];
const TAIL_LIMITS: ReadonlySet<string> = new Set(['tailRatio', 'tailSamples'] satisfies (keyof typeof Thresholds.fields)[]);

// --- [TYPES] ---------------------------------------------------------------------------

type Run = Parameters<typeof Comparison.measure<Error, NxRuntime['Services']>>[0];

type Benchmarks = Pick<Run, 'ecosystem' | 'host'> & {
    readonly suites?: Array.NonEmptyReadonlyArray<string>;
    readonly outputPath?: string;
    readonly compared?: boolean;
    readonly prepare: (checkout: { readonly root: string; readonly environment: Record.ReadonlyRecord<string, string> }, suite: string) => Effect.Effect<Run['head'], Error, NxRuntime['Services']>;
};

const limits = Record.map(Thresholds.fields, (field) => field.pipe(Schema.toType, Schema.optionalKey));

const Session = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Folder relative to the workspace root holding one <suite>.bench.json per suite, those of an earlier run removed as a run starts' }),
    suite: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Suite to measure among those a plugin names, else the suite name of the report, defaulting to the Nx project name' }),
    ...checkOutMergeBase.options,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const benchmarkExecutor = <const F extends Record.ReadonlyRecord<string, Schema.Top & { readonly DecodingServices: never }>>(
    { description, options, distorting = METAL_DIAGNOSTICS, thresholds = {} }: { readonly description: string; readonly options: F; readonly distorting?: readonly string[]; readonly thresholds?: typeof Thresholds.Encoded },
    body: (...task: Parameters<Parameters<typeof executor<Schema.Struct<F & typeof Session.fields>>>[1]>) => Effect.Effect<Benchmarks | undefined, Error | readonly Error[] | Cause.Done<string>, NxRuntime['Services']>,
) => {
    const defaultedLimits = Record.map(limits, (field, name) => (thresholds[name] === undefined ? field : field.annotate({ default: thresholds[name] })));
    const fields: F & typeof Session.fields = { ...options, ...Session.fields, ...Record.filter(defaultedLimits, (_, name) => thresholds.tailRatio !== 0 || !TAIL_LIMITS.has(name)) };
    const compare = Effect.fnUntraced(function* ({ ecosystem, suites, prepare, host, outputPath, compared = true }: Benchmarks, taskOptions: unknown, context: Parameters<typeof body>[1]) {
        const { root, project } = context;
        const { base, suite, outputPath: folder, ...stricter } = yield* decodeSession(taskOptions);
        const selected = suites === undefined ? Array.of(suite ?? project.name) : suites.filter((name) => suite === undefined || name === suite);
        yield* selected.length > 0 ? Effect.void : BenchmarkError.of({ _tag: 'Missing', expected: `suite ${suite}`, searched: suites ?? [] }, project.name);
        const fs = yield* FileSystem.FileSystem;
        const reports = UndefinedOr.map(folder ?? outputPath, (directory) => resolve(root, directory));
        const distorted = distorting.filter((name) => !['', '0', undefined].includes(process.env[name])).map((name) => `${name}=${process.env[name]}`);
        yield* distorted.length === 0 ? Effect.void : BenchmarkError.of({ _tag: 'Refused', detail: 'variables of the environment distort a measured run', findings: distorted }, project.name);
        yield* Effect.forEach(Array.fromNullishOr(reports), (directory) => fs.glob(`*${ENDING}`, { root: directory }).pipe(Effect.flatMap(Effect.forEach((file) => fs.remove(join(directory, file))))));
        const { head, base: prior } = compared ? yield* checkOutMergeBase(context, { base }) : { head: { root, environment: {} }, base: undefined };
        yield* Effect.validate(
            selected,
            Effect.fnUntraced(function* (name) {
                const [latest, previous] = yield* Effect.all([prepare(head, name), prior === undefined ? Effect.undefined : Effect.map(prepare(prior, name), (measure) => ({ commit: prior.sha, measure }))], { concurrency: 'unbounded' });
                yield* Comparison.measure({ ecosystem, suite: name, head: latest, base: previous, thresholds: { ...thresholds, ...stricter }, ...(host !== undefined && { host }), report: UndefinedOr.map(reports, (directory) => join(directory, `${NxWorkspace.slug(name)}${ENDING}`)) });
            }),
            { discard: true },
        );
    });
    return executor(Schema.Struct(fields).annotate({ description }), function* (taskOptions, context) {
        const benchmarks = yield* body(taskOptions, context);
        yield* benchmarks === undefined ? Effect.void : compare(benchmarks, taskOptions, context);
    });
};

const decodeSession = Schema.decodeUnknownEffect(Session.mapFields(Struct.assign(limits)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchmarkExecutor };
