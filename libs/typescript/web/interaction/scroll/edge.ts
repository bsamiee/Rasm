import { Effect, Number, Schema, Stream } from 'effect';
import { scrollers } from '#/scroll/scrollers';

// --- [VALUES] --------------------------------------------------------------------------

const frames = { minimum: 1, maximum: 1000 / 30 };

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ edge: Schema.optionalKey(Schema.Finite), speed: Schema.optionalKey(Schema.Finite) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const frame = Effect.callback<number>((resume) => {
    const handle = requestAnimationFrame((time) => resume(Effect.succeed(time)));
    return Effect.sync(() => cancelAnimationFrame(handle));
});

const push = (start: number, end: number, at: number, { edge = 48, speed = 1200 }: typeof Options.Type, elapsed: number) => {
    const zone = Number.min(edge, (end - start) / 2);
    const near = Number.min(at - start, end - at);
    return near >= zone ? 0 : Math.ceil(speed * (elapsed / 1000) * (1 - Number.max(near, 0) / zone)) * (at - start < end - at ? -1 : 1);
};

const EdgeScroll = {
    Options,
    stream: (node: Element, points: Stream.Stream<{ readonly x: number; readonly y: number }>, options: typeof Options.Type = {}): Stream.Stream<{ readonly x: number; readonly y: number }> =>
        points.pipe(
            Stream.switchMap((point) => {
                const around = scrollers(node);
                const advance = (elapsed: number) =>
                    around.some(({ element, frame: box }) => {
                        const { left, right, top, bottom } = box();
                        const { scrollLeft, scrollTop } = element;
                        element.scrollBy({ left: push(left, right, point.x, options, elapsed), top: push(top, bottom, point.y, options, elapsed), behavior: 'instant' });
                        return element.scrollLeft !== scrollLeft || element.scrollTop !== scrollTop;
                    });
                return Stream.fromEffectRepeat(frame).pipe(
                    Stream.mapAccum(
                        () => performance.now(),
                        (last, time) => [time, [Number.clamp(time - last, frames)]] as const,
                    ),
                    Stream.takeWhile(advance),
                    Stream.as(point),
                    Stream.prepend([point]),
                );
            }),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { EdgeScroll };
