import { Array, Effect } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const animationsOf = (root: Element) => {
    const timed = Effect.sync(() =>
        root.getAnimations({ subtree: true }).flatMap((animation) => {
            const { delay = 0, endTime } = animation.effect?.getComputedTiming() ?? {};
            return animation.timeline === root.ownerDocument.timeline && typeof endTime === 'number' ? [{ animation, delay, end: endTime }] : [];
        }),
    );
    return {
        seek: (at: (timing: { readonly delay: number; readonly end: number }) => number) =>
            Effect.map(
                timed,
                Array.map(({ animation, ...timing }) => {
                    animation.pause();
                    return Object.assign(animation, { currentTime: at(timing) });
                }),
            ),
        finish: Effect.flatMap(timed, (held) =>
            Effect.forEach(
                held.filter(({ end }) => Number.isFinite(end)),
                ({ animation }) =>
                    Effect.promise(() => {
                        animation.finish();
                        return animation.finished;
                    }),
                { concurrency: 'unbounded', discard: true },
            ),
        ),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { animationsOf };
