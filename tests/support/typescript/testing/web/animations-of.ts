import { Array, Cause, Duration, Effect } from 'effect';
import { nextFrame } from '#/web/next-frame';

// --- [OPERATIONS] ----------------------------------------------------------------------

const animationsWithin = (root: Element): readonly Animation[] => [...root.getAnimations({ subtree: true }), ...[root, ...root.querySelectorAll('*')].flatMap(({ shadowRoot }) => [...(shadowRoot?.children ?? [])].flatMap(animationsWithin))];

const animationsOf = (root: Element) => {
    const running = Effect.sync(() => animationsWithin(root).filter(({ timeline }) => timeline === root.ownerDocument.timeline));
    const ending = Effect.map(running, (animations) => animations.filter(({ effect, playbackRate }) => playbackRate !== 0 && Number.isFinite(effect?.getComputedTiming().endTime)));
    return {
        seek: (at: { readonly progress: number } | { readonly elapsed: Duration.Input }) =>
            running.pipe(
                Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => new Cause.NoSuchElementError(`No animation runs in <${root.localName}> to seek`)),
                Effect.map(
                    Array.map((animation) => {
                        const { delay = 0, duration, activeDuration, iterations } = animation.effect?.getComputedTiming() ?? {};
                        const length = Number(iterations === Infinity ? duration : activeDuration);
                        animation.pause();
                        return Object.assign(animation, { currentTime: 'progress' in at ? delay + length * at.progress : Duration.toMillis(at.elapsed) });
                    }),
                ),
            ),
        settle: nextFrame.pipe(Effect.andThen(ending), Effect.repeat({ until: (animations) => !animations.some(({ playState }) => playState === 'running') }), Effect.asVoid),
        finish: ending.pipe(
            Effect.map((animations) => animations.forEach((animation) => animation.finish())),
            Effect.andThen(nextFrame),
        ),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { animationsOf };
