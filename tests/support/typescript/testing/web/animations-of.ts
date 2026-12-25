import { Array, Effect } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const animationsOf = (root: Element) => {
    const timed = Effect.sync(() =>
        root.getAnimations({ subtree: true }).flatMap((animation) => {
            const { delay = 0, duration, endTime, iterations } = animation.effect?.getComputedTiming() ?? {};
            const endless = iterations === Infinity;
            return animation.timeline === root.ownerDocument.timeline ? [{ animation, endless, delay, end: endless ? delay + Number(duration) : Number(endTime) }] : [];
        }),
    );
    return {
        seek: (at: (timing: { readonly delay: number; readonly end: number }) => number) =>
            Effect.map(
                timed,
                Array.map(({ animation, delay, end }) => {
                    animation.pause();
                    return Object.assign(animation, { currentTime: at({ delay, end }) });
                }),
            ),
        finish: Effect.flatMap(timed, (held) =>
            Effect.forEach(
                held.filter(({ endless }) => !endless),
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
