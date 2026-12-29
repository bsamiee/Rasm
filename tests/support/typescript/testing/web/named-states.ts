import { assert, it } from '@effect/vitest';
import type { CDPSession } from '@vitest/browser-playwright';
import { Array, Effect, Predicate, Record, Struct } from 'effect';
import { Case } from 'effect/ui/testing';
import { cdp } from 'vitest/browser';
import { countLayouts } from '#/web/count-layouts';
import { emulateMedia } from '#/web/emulate-media';
import { nextFrame } from '#/web/next-frame';
import { openCase } from '#/web/open-case';
import { scanAccessibility } from '#/web/scan-accessibility';

// --- [VALUES] --------------------------------------------------------------------------

const FRAMES = 4;
const MOMENTS = [0.13, 0.29, 0.47, 0.71];
const TRAVEL = ['offsetDistance', 'rotate', 'scale', 'transform', 'translate'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type State = Parameters<typeof openCase>[0];

// --- [OPERATIONS] ----------------------------------------------------------------------

const members = (values: readonly unknown[]) => values.filter(Predicate.isObject).flatMap(Object.values<unknown>);

const running = Effect.sync(() =>
    document
        .getAnimations()
        .filter(({ playState, timeline }) => playState === 'running' && timeline === document.timeline)
        .flatMap((animation) => (animation.effect instanceof KeyframeEffect && Number(animation.effect.getComputedTiming().duration) > 0 ? [{ animation, effect: animation.effect }] : [])),
);

const animated = Effect.map(running, (played) => played.flatMap(({ effect }) => effect.getKeyframes().flatMap((frame) => Struct.keys(Struct.omit(frame, ['composite', 'computedOffset', 'easing', 'offset'])))));

const travelled = Effect.map(running, (played) =>
    played.flatMap(({ animation, effect }) => {
        const { currentTime } = animation;
        const { delay = 0, duration } = effect.getComputedTiming();
        const drawn = MOMENTS.map((progress) => {
            Object.assign(animation, { currentTime: delay + Number(duration) * progress });
            return effect.target === null ? undefined : Struct.pick(getComputedStyle(effect.target, effect.pseudoElement), TRAVEL);
        });
        Object.assign(animation, { currentTime });
        return TRAVEL.filter((property) => Array.dedupe(drawn.map((style) => style?.[property])).length > 1);
    }),
);

const laidOut = Effect.gen(function* () {
    const properties = yield* animated;
    const layouts = properties.length === 0 ? 0 : yield* countLayouts(Effect.repeat(nextFrame, { times: FRAMES - 1 }));
    return layouts < FRAMES ? [] : properties;
});

const pressEach = Effect.fnUntraced(function* (observe: Effect.Effect<readonly string[]>) {
    const drawn = Effect.andThen(nextFrame, nextFrame);
    yield* drawn;
    const seen = yield* Effect.forEach(document.querySelectorAll('button').keys(), (at) =>
        Effect.suspend(() => {
            document.querySelectorAll('button')[at]?.click();
            return Effect.andThen(drawn, observe);
        }),
    );
    return Array.dedupe(seen.flat());
});

const countListeners = Effect.promise(async () => {
    const session: CDPSession = cdp();
    await session.send('Performance.enable');
    await session.send('HeapProfiler.collectGarbage');
    const { metrics } = await session.send('Performance.getMetrics');
    return metrics.find(({ name }) => name === 'JSEventListeners')?.value ?? assert.fail('Missing JSEventListeners metric');
});

const from = async (modules: Readonly<Record<string, () => Promise<unknown>>>) => {
    const loaded = await Promise.all(Record.values(modules).map((load) => load()));
    return members(members(loaded)).filter((value): value is State => Case.isCase(value));
};

const NamedStates = {
    from,
    suite: async (modules: Parameters<typeof from>[0]) => {
        it.live.each(await from(modules))(
            '$name serves everyone, animates without layout and leaves nothing behind',
            Effect.fnUntraced(function* (state) {
                assert.deepStrictEqual(yield* NamedStates.faults(state), []);
            }),
        );
    },
    faults: Effect.fnUntraced(function* (state: State) {
        const opened = openCase(state);
        const { scanned, layout } = yield* opened.pipe(
            Effect.flatMap(({ container }) => Effect.all({ scanned: Effect.promise(() => scanAccessibility(container)), layout: pressEach(laidOut) })),
            Effect.scoped,
        );
        const first = yield* countListeners;
        const reduced = yield* emulateMedia({ reducedMotion: 'reduce' }).pipe(Effect.andThen(opened), Effect.andThen(pressEach(travelled)), Effect.scoped);
        const second = yield* countListeners;
        const openedAgain = opened.pipe(Effect.andThen(pressEach(Effect.succeed([]))), Effect.scoped, Effect.andThen(countListeners));
        const leaked = first < second && second < (yield* openedAgain);
        return [...scanned.filter(({ outcome }) => outcome === 'violations').map(({ rule, target }) => `${rule}: ${target}`), ...layout.map((property) => `lays out each frame: ${property}`), ...reduced.map((property) => `travels under reduced motion: ${property}`), ...(leaked ? ['leaves a listener behind'] : [])];
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { NamedStates };
