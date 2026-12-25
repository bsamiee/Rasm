import { Chunk, MutableRef, Stream } from 'effect';
import { Sse } from 'effect/encoding';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEvents = <E, R>(chunks: Stream.Stream<string, E, R>, options?: Sse.DecodeOptions): Stream.Stream<Sse.AnyEvent, E | Sse.SseError, R> =>
    Stream.suspend(() => {
        const decoded = MutableRef.make(Chunk.empty<Sse.AnyEvent>());
        const parser = Sse.makeParser((event) => {
            MutableRef.update(decoded, Chunk.append(event));
        }, options);
        return Stream.flatMap(chunks, (chunk) => {
            const failure = parser.feed(chunk);
            const fed = decoded.pipe(MutableRef.getAndSet(Chunk.empty()), Stream.fromIterable);
            return failure === undefined ? fed : Stream.concat(fed, Stream.fail(failure));
        });
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { decodeEvents };
