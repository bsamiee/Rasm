import { assert, it } from '@effect/vitest';
import { Effect, Fiber } from 'effect';
import { vi } from 'vitest';
import { animationsOf } from '#/web/animations-of';
import { attachElement } from '#/web/attach-element';

// --- [FIXTURES] ------------------------------------------------------------------------

const nest = (host: Element) => {
    const child = document.createElement('div');
    host.attachShadow({ mode: 'open' }).append(child);
    return child;
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'seeks each animation within its own delay and turn, and refuses an element at rest',
    Effect.fnUntraced(function* () {
        const element = yield* attachElement('div');
        const { seek } = animationsOf(element);
        const place = () => [getComputedStyle(element).opacity, getComputedStyle(element).translate].map(Number.parseFloat);
        const { message } = yield* Effect.flip(seek({ progress: 0.5 }));
        assert.include(message, 'No animation runs in <div>');
        element.animate({ opacity: [0, 1] }, { duration: 1000, delay: 500, endDelay: 700, fill: 'both' });
        element.animate({ translate: ['0px', '100px'] }, { duration: 400, iterations: Infinity });

        yield* seek({ progress: 0.25 });
        assert.deepStrictEqual(place(), [0.25, 25]);

        yield* seek({ elapsed: '300 millis' });
        assert.deepStrictEqual(place(), [0, 75]);
    }),
);

it.effect(
    'finishes what can end, and goes on once the page heard it',
    Effect.fnUntraced(function* () {
        const element = yield* attachElement('div');
        const listener = vi.fn<(end: TransitionEvent) => void>();
        element.addEventListener('transitionend', listener);
        element.setAttribute('style', 'opacity: 1; transition: opacity 5s');
        const still = element.animate({ rotate: ['0deg', '90deg'] }, 1000);
        const reversed = element.animate({ translate: ['0px', '100px'] }, { duration: 1000, fill: 'both' });
        const endless = element.animate({ scale: [1, 2] }, { duration: 1000, iterations: Infinity });
        still.playbackRate = 0;
        reversed.reverse();
        assert.strictEqual(getComputedStyle(element).opacity, '1');
        element.style.setProperty('opacity', '0');

        yield* animationsOf(element).finish;

        assert.deepStrictEqual(
            listener.mock.calls.map(([{ propertyName }]) => propertyName),
            ['opacity'],
        );
        assert.deepStrictEqual(
            [still, reversed, endless].map(({ playState }) => playState),
            ['running', 'finished', 'running'],
        );
        assert.strictEqual(getComputedStyle(element).translate, '0px');
    }),
);

it.live(
    'waits for the last of what moves, through a transition another one replaces',
    Effect.fnUntraced(function* () {
        const element = yield* attachElement('div');
        element.setAttribute('style', 'opacity: 1; transition: opacity 200ms linear');
        assert.strictEqual(getComputedStyle(element).opacity, '1');
        element.style.setProperty('opacity', '0');
        const [replaced] = element.getAnimations();
        const endless = element.animate({ scale: [1, 2] }, { duration: 1000, iterations: Infinity });
        const waiting = yield* Effect.forkChild(animationsOf(element).settle, { startImmediately: true });
        yield* Effect.promise(() => vi.waitUntil(() => Number.parseFloat(getComputedStyle(element).opacity) < 0.8));
        element.style.setProperty('opacity', '1');

        yield* Fiber.join(waiting);
        assert.deepStrictEqual([replaced?.playState, endless.playState, getComputedStyle(element).opacity], ['idle', 'running', '1']);
    }),
);

it.effect(
    'reaches what moves inside a nested shadow root',
    Effect.fnUntraced(function* () {
        const host = yield* attachElement('div');
        const moving = nest(nest(host));
        moving.animate({ opacity: [0, 1] }, { duration: 1000, fill: 'both' });
        const { seek, finish } = animationsOf(host);

        yield* seek({ progress: 0.25 });
        assert.strictEqual(getComputedStyle(moving).opacity, '0.25');

        yield* finish;
        assert.strictEqual(getComputedStyle(moving).opacity, '1');
    }),
);
