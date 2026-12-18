import { BenchmarkError } from '@rasm/benchmark/errors';
import { Array, type Cause, Duration, Effect, Formatter, Record, Schema, Struct } from 'effect';
import { McpClient, McpSchema } from 'effect/ai';

// --- [MODELS] --------------------------------------------------------------------------

const Reply = Schema.Struct({ result: Schema.Unknown });
const Opened = Schema.Struct({ handle: Schema.NonEmptyString });
const Timed = Schema.Struct({ hostMs: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), digest: Schema.String });
const Viewed = Schema.Struct({ object: Schema.Struct({ width: Schema.Int.check(Schema.isGreaterThan(0)), height: Schema.Int.check(Schema.isGreaterThan(0)) }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const openAtelierSession = Effect.fnUntraced(function* (application: string, { mode }: { readonly mode: 'compare' | 'smoke' }) {
    const client = yield* McpClient.McpClient;
    const tools = Record.fromIterableBy(yield* client.listTools(), Struct.get('name'));
    const tool = (name: string) => Effect.fromOption(Record.get(tools, name), () => BenchmarkError.of({ _tag: 'Missing', expected: `Atelier tool ${name}` }, application));
    const { handle } = yield* Effect.flatMap(tool('applications'), (found) => client.callTool({ tool: found, arguments: { action: 'open', application, activate: false }, schema: Opened }));
    const script = yield* tool('execute_script');
    const view = yield* tool('view');
    const run = <S extends Schema.Top>(code: string, schema: S) => client.callTool({ tool: script, arguments: { handle, code }, schema: Reply }).pipe(Effect.flatMap(({ result }) => Schema.decodeUnknownEffect(schema)(result)));
    return {
        run,
        timeScript: (code: string) =>
            run(code, Timed).pipe(
                Effect.timed,
                Effect.map(([wall, { hostMs, digest }]) => ({ durations: { wall_ns: wall, host_ns: Duration.millis(hostMs) }, digest })),
            ),
        timeView: (specifier: string) =>
            Effect.timed(client.callTool({ tool: view, arguments: { handle, of: 'object', id: specifier } })).pipe(
                Effect.flatMap(([wall, { content, structuredContent }]) => Effect.map(Schema.decodeUnknownEffect(Viewed)(structuredContent), ({ object: { width, height } }) => ({ durations: { wall_ns: wall }, digest: `${content.filter(Schema.is(McpSchema.ImageContent)).length} image, ${width / height} wide` }))),
            ),
        measure: (cases: readonly { readonly name: string; readonly timed: Effect.Effect<{ readonly durations: Record.ReadonlyRecord<string, Duration.Duration>; readonly digest: string }, Cause.YieldableError>; readonly expected: string; readonly restore?: Effect.Effect<unknown, Cause.YieldableError> }[]) =>
            Effect.forEach(cases, ({ name, timed, expected, restore = Effect.void }) => {
                const checked = timed.pipe(
                    Effect.tap(() => restore),
                    Effect.filterOrFail(
                        ({ digest }) => digest === expected,
                        ({ digest }) => BenchmarkError.of({ _tag: 'Mismatch', expected, actual: digest }, name),
                    ),
                );
                return Effect.replicateEffect(checked, mode === 'compare' ? 1 : 0, { discard: true }).pipe(
                    Effect.andThen(Effect.all(Array.makeBy(mode === 'compare' ? 6 : 1, () => checked))),
                    Effect.map((samples) => ({
                        name,
                        digest: expected,
                        metrics: Record.map(
                            Array.groupBy(
                                samples.flatMap(({ durations }) => Record.toEntries(durations)),
                                ([metric]) => metric,
                            ),
                            (entries) => ({ samples: Array.map(entries, ([, duration]) => Duration.toMillis(duration) * 1e6) }),
                        ),
                    })),
                    Effect.catch((error) => Effect.succeed({ name, metrics: {}, error: Formatter.format(error) })),
                );
            }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openAtelierSession };
