import { Stream } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const withLatest = <Args, A>(initial: Args, changes: Stream.Stream<Args>, events: Stream.Stream<A>): Stream.Stream<readonly [event: A, latest: Args]> =>
    Stream.merge(
        Stream.map(changes, (latest) => ({ latest })),
        Stream.map(events, (event) => ({ event })),
    ).pipe(
        Stream.mapAccum(
            () => initial,
            (latest, input): readonly [Args, readonly (readonly [A, Args])[]] => ('latest' in input ? [input.latest, []] : [latest, [[input.event, latest]]]),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { withLatest };
