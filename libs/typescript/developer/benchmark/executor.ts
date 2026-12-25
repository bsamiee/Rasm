import { join, resolve } from 'node:path';
import { checkouts } from '@rasm/nx/checkouts';
import { executor } from '@rasm/nx/executor';
import type { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { type Array, type Cause, Effect, FileSystem, Option, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import { Comparison } from '#/comparison';
import type { Suite } from '#/suite';
import { Thresholds } from '#/thresholds';

// --- [VALUES] --------------------------------------------------------------------------

const ENDING = '.bench.json';

// --- [TYPES] ---------------------------------------------------------------------------

type Benchmarks<S extends object> = {
    readonly ecosystem: string;
    readonly suites?: Array.NonEmptyReadonlyArray<string>;
    readonly prepare: (checkout: { readonly root: string; readonly environment: Record.ReadonlyRecord<string, string> }, suite: string) => Effect.Effect<S, Error, Runtime['Services']>;
    readonly measure: (side: S, round: { readonly suite: string; readonly folder: string; readonly scratch: string }) => Effect.Effect<(typeof Suite.Measurement)['Encoded'], Error, Runtime['Services']>;
    readonly host?: Partial<Suite['host']>;
    readonly outputDir?: string;
    readonly compared?: boolean;
};

const Session = Schema.Struct({
    outputDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Directory relative to the workspace root holding one <suite>.bench.json per suite, those of an earlier run removed as a run starts' }),
    suite: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Suite name of the report, defaulting to the Nx project name' }),
    minPairs: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))).annotate({ description: 'Least pairs of rounds a comparison measures, raised to the count its thresholds need' }),
    ...checkouts.options,
});
const Limits = Schema.Struct(Record.map(Thresholds.fields, (field) => field.pipe(Schema.toType, Schema.optionalKey)));
const Judged = Session.mapFields(Struct.assign(Limits.fields));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const decodeSession = Schema.decodeUnknownEffect(Session);
const decodeLimits = Schema.decodeUnknownEffect(Limits);

const benchmarkExecutor = <const F extends Record.ReadonlyRecord<string, Schema.Top & { readonly DecodingServices: never }>, S extends object>(
    { description, options, thresholds = {} }: { readonly description: string; readonly options: F; readonly thresholds?: typeof Thresholds.Encoded },
    body: (...task: Parameters<Parameters<typeof executor<Schema.Struct<F & typeof Judged.fields>>>[1]>) => Benchmarks<S> | Effect.fn.Return<Benchmarks<S> | undefined, Error | readonly Error[] | Cause.Done<string>, Runtime['Services']>,
) => {
    const limits = Record.map(Limits.fields, (field, name) => (thresholds[name] === undefined ? field : field.annotate({ default: thresholds[name] })));
    const fields: F & typeof Judged.fields = { ...options, ...Judged.fields, ...limits };
    return executor(Schema.Struct(fields).annotate({ description }), function* (stated, context) {
        const { root, project } = context;
        const planned = body(stated, context);
        yield* UndefinedOr.match(Predicate.isIterable(planned) ? yield* Effect.gen(() => planned) : planned, {
            onUndefined: () => Effect.void,
            onDefined: Effect.fnUntraced(function* ({ ecosystem, suites, prepare, measure, host, outputDir, compared = true }) {
                const [session, stricter, fs] = yield* Effect.all([decodeSession(stated), decodeLimits(stated), FileSystem.FileSystem]);
                const reports = Option.fromUndefinedOr(outputDir ?? session.outputDir).pipe(Option.map((folder) => resolve(root, folder)));
                yield* reports.pipe(
                    Option.map((folder) => fs.glob(`*${ENDING}`, { root: folder }).pipe(Effect.flatMap(Effect.forEach((file) => fs.remove(join(folder, file)), { concurrency: 'unbounded', discard: true })))),
                    Effect.transposeOption,
                );
                const sides = compared ? yield* checkouts(context, session) : { head: { root, environment: {} } };
                yield* Effect.validate(
                    suites ?? [session.suite ?? project.name],
                    Effect.fnUntraced(function* (suite) {
                        const [head, base] = yield* Effect.all([prepare(sides.head, suite), 'base' in sides ? Effect.map(prepare(sides.base, suite), (side) => ({ ...side, sha: sides.base.sha })) : Effect.undefined], { concurrency: 'unbounded' });
                        const report = reports.pipe(
                            Option.map((folder) => join(folder, `${NxWorkspace.slug(suite)}${ENDING}`)),
                            Option.getOrUndefined,
                        );
                        yield* Comparison.measure({ ecosystem, suite, head, base, measure, thresholds: { ...thresholds, ...stricter }, ...(host !== undefined && { host }), minimum: session.minPairs, report });
                    }),
                    { discard: true },
                );
            }),
        });
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchmarkExecutor };
