import { type Effect, Function, Match, Record, Stream } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Call = Effect.Effect<unknown, unknown, unknown> | Stream.Stream<unknown, unknown, unknown>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const mapCalls = (client: Record.ReadonlyRecord<string, (input: unknown, options: object) => Call>, map: (call: Call, method: string) => Call): object =>
    Record.map(
        client,
        (call, method) =>
            (input: unknown, { asQueue = false, ...options }: { readonly asQueue?: boolean | undefined; readonly streamBufferSize?: number | undefined } = {}) =>
                Match.value(map(call(input, options), method)).pipe(
                    Match.when(Stream.isStream, <A, E, R>(stream: Stream.Stream<A, E, R>) => (asQueue ? Stream.toQueue(stream, { capacity: options.streamBufferSize ?? 1 }) : stream)),
                    Match.orElse(Function.identity),
                ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { mapCalls };
