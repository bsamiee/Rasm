import { hash } from 'node:crypto';
import type { Suite } from '@rasm/nx/benchmark/suite';
import { Array, type Cause, Context, Duration, Effect, flow, Formatter, Function, Layer, Option, Record, Result, Schema, Struct } from 'effect';
import { McpClient, McpClientError, McpSchema } from 'effect/ai';

// --- [TYPES] ---------------------------------------------------------------------------

type Probe = { readonly metrics: Partial<Record<keyof typeof METRICS, number>>; readonly digest: string };
type Benchmark = (typeof Suite.Encoded)['benchmarks'][number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const METRICS = {
    wall_ms: { part: '', name: 'wall_ns', scale: 1e6 },
    host_ms: { part: ' > host', name: 'wall_ns', scale: 1e6 },
    phys_footprint_slope_bytes: { part: '', name: 'footprint_growth_bytes', scale: 1 },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Reply = Schema.Struct({ result: Schema.Unknown });
const Opened = Schema.Struct({ handle: Schema.NonEmptyString, target: Schema.NonEmptyString });
const Listed = Schema.Struct({ instances: Schema.Array(Schema.Struct({ instance: Schema.String, usage: Schema.optionalKey(Schema.Struct({ footprint: Schema.optionalKey(Schema.Finite) })) })) });
const Timed = Schema.Struct({ hostMs: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), digest: Schema.NonEmptyString });
const Rendered = Schema.Struct({ object: Schema.Struct({ width: Schema.Int.check(Schema.isGreaterThan(0)), height: Schema.Int.check(Schema.isGreaterThan(0)) }) });

// --- [SERVICES] ------------------------------------------------------------------------

class AtelierSession extends Context.Service<AtelierSession>()('@rasm/bench-atelier/session/AtelierSession', {
    make: Effect.fnUntraced(function* (application: string, plan: { readonly warmup: number; readonly iterations: number; readonly cycles: number }) {
        const client = yield* McpClient.McpClient;
        const tools = Record.fromIterableBy(yield* client.listTools(), Struct.get('name'));
        const tool = (name: string) => Record.get(tools, name).pipe(Effect.fromOption(() => new McpClientError.McpClientError({ reason: new McpClientError.UnsupportedError({ description: `Atelier serves no ${name} tool` }) })));
        const call = <S extends Schema.Top>(name: string, args: Record.ReadonlyRecord<string, unknown>, schema: S) => tool(name).pipe(Effect.flatMap((found) => client.callTool({ tool: found, arguments: args, schema })));
        const { handle, target } = yield* call('applications', { action: 'open', application, activate: false }, Opened);
        const run = <S extends Schema.Top>(code: string, schema: S) => call('execute_script', { handle, code }, Reply).pipe(Effect.flatMap(({ result }) => Schema.decodeUnknownEffect(schema)(result)));
        return {
            plan,
            run,
            sample: (code: string) =>
                run(code, Timed).pipe(
                    Effect.timed,
                    Effect.map(([wall, { hostMs, digest }]): Probe => ({ metrics: { wall_ms: Duration.toMillis(wall), host_ms: hostMs }, digest })),
                ),
            footprint: call('applications', { handle, action: 'list', application }, Listed).pipe(
                Effect.flatMap(({ instances }) =>
                    Array.findFirst(instances, ({ instance }) => instance === target).pipe(
                        Option.flatMap(({ usage }) => Option.fromUndefinedOr(usage?.footprint)),
                        Effect.fromOption(() => unreported(`Atelier reported no footprint of ${target}`)),
                    ),
                ),
            ),
            render: (specifier: string) =>
                tool('view').pipe(
                    Effect.flatMap((found) => Effect.timed(client.callTool({ tool: found, arguments: { handle, of: 'object', id: specifier } }))),
                    Effect.filterOrFail(
                        ([, result]) => result.isError !== true,
                        ([, result]) => new McpClientError.McpClientError({ reason: new McpClientError.ToolError({ result }) }),
                    ),
                    Effect.flatMap(([wall, result]) =>
                        Effect.all({
                            rendered: Schema.decodeUnknownEffect(Rendered)(result.structuredContent),
                            image: Array.findFirst(result.content, Schema.is(McpSchema.ImageContent)).pipe(Effect.fromOption(() => unreported(`view of ${specifier} returned no image`))),
                        }).pipe(Effect.map(({ rendered: { object }, image }): Probe => ({ metrics: { wall_ms: Duration.toMillis(wall) }, digest: `render:${object.width}x${object.height}:${hash('sha256', image.data)}` }))),
                    ),
                ),
            measure: (rows: readonly { readonly name: string; readonly probe: Effect.Effect<Probe, Cause.YieldableError>; readonly before?: Effect.Effect<unknown, Cause.YieldableError>; readonly after?: Effect.Effect<unknown, Cause.YieldableError>; readonly agrees?: string }[]) =>
                Effect.forEach(rows, ({ name, probe, before = Effect.void, after = Effect.void }) => {
                    const once = before.pipe(
                        Effect.andThen(probe),
                        Effect.tap(() => after),
                    );
                    return Effect.replicateEffect(once, plan.warmup, { discard: true }).pipe(
                        Effect.andThen(Effect.all(Array.makeBy(plan.iterations, () => once))),
                        Effect.result,
                        Effect.map(
                            Result.match({
                                onSuccess: (probes): Array.NonEmptyReadonlyArray<Benchmark> => {
                                    const [digest, ...others] = Array.dedupe(Array.map(probes, Struct.get('digest')));
                                    const parts = Map.groupBy(
                                        Record.toEntries(METRICS).flatMap(([key, { part, name: metric, scale }]) =>
                                            Array.match(
                                                Array.flatMap(probes, ({ metrics }) => Array.fromNullishOr(metrics[key]).map((value) => value * scale)),
                                                { onEmpty: () => [], onNonEmpty: (samples) => [{ part, metric, samples }] },
                                            ),
                                        ),
                                        Struct.get('part'),
                                    );
                                    const entries = parts
                                        .entries()
                                        .map(([part, series]): Benchmark => ({ name: `${name}${part}`, metrics: Record.fromEntries(series.map(({ metric, samples }) => [metric, { samples }] as const)) }))
                                        .toArray();
                                    const main = { name, metrics: Array.findFirst(entries, (entry) => entry.name === name).pipe(Option.match({ onNone: () => ({}), onSome: Struct.get('metrics') })) };
                                    return Array.match(others, {
                                        onEmpty: () =>
                                            Array.prepend(
                                                entries.filter((entry) => entry.name !== name).map((entry) => ({ ...entry, digest })),
                                                { ...main, digest },
                                            ),
                                        onNonEmpty: (rest) => [{ ...main, error: `iterations returned unequal digests ${[digest, ...rest].join(', ')}` }],
                                    });
                                },
                                onFailure: (error): Array.NonEmptyReadonlyArray<Benchmark> => [{ name, metrics: {}, error: Formatter.format(error) }],
                            }),
                        ),
                    );
                }).pipe(
                    Effect.map((grouped) => {
                        const members = Array.filterMap(Array.zip(rows, grouped), ([{ agrees }, [{ name, digest }]]) => Result.fromOption(Option.all({ group: Option.fromUndefinedOr(agrees), digest: Option.fromUndefinedOr(digest) }).pipe(Option.map((found) => ({ ...found, name }))), Function.constVoid));
                        const split = Record.filter(Array.groupBy(members, Struct.get('group')), (group) => Array.dedupe(Array.map(group, Struct.get('digest'))).length > 1);
                        return grouped.flat().map((measured) =>
                            Option.match(
                                Array.findFirst(Record.toEntries(split), ([, group]) => Array.some(group, ({ name }) => measured.name.startsWith(name))),
                                { onNone: () => measured, onSome: ([group]) => ({ ...measured, error: `digest disagrees across the ${group} workloads` }) },
                            ),
                        );
                    }),
                ),
        };
    }),
}) {
    static readonly layer = flow(AtelierSession.make, Layer.effect(AtelierSession));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unreported = (description: string) => new McpClientError.McpClientError({ reason: new McpClientError.ValidationError({ description }) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { AtelierSession };
