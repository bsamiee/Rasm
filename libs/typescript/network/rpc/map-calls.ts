import { type Effect, Record, Stream } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Call<E, R> = Effect.Effect<unknown, E, R> | Stream.Stream<unknown, E, R>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const mapCalls = <E, R, Failure = E>(client: Record.ReadonlyRecord<string, (input: unknown, options: object) => Call<E, R>>, map: (call: Call<E, R>, method: string) => Call<Failure, R>): object =>
    Record.map(client, (call, method) => (input: unknown, { asQueue = false, ...options }: { readonly asQueue?: boolean | undefined; readonly streamBufferSize?: number | undefined } = {}) => {
        const result = map(call(input, options), method);
        return asQueue && Stream.isStream(result) ? Stream.toQueue(result, { capacity: options.streamBufferSize ?? 1 }) : result;
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { mapCalls };
