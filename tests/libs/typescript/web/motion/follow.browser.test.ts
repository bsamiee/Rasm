import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { Follow } from '@rasm/web-motion/follow';
import { Transition } from '@rasm/web-motion/transition';
import { Array, Effect, Queue, Stream } from 'effect';
import { HtmlSubscription } from 'effect/ui/html';
import { TestAnimationFrames } from 'effect/ui/html/testing';
import { page, userEvent } from 'vitest/browser';
import { FollowCases } from '#/follow.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const slow = Transition.spring('600 millis');

const quick = Transition.spring('100 millis');

const critical = ({ from, to, velocity, visual }: { readonly from: number; readonly to: number; readonly velocity: number; readonly visual: number }, seconds: number) => {
    const omega = (2 * Math.PI) / (visual * 1.2);
    const offset = from - to;
    const rate = velocity + omega * offset;
    const decay = Math.exp(-omega * seconds);
    return { value: to + (offset + rate * seconds) * decay, velocity: (rate - omega * (offset + rate * seconds)) * decay };
};

const follow = Effect.fnUntraced(function* (first: typeof Follow.Options.Type, travel: string) {
    const node = yield* attachElement('div');
    node.style.setProperty('--motion-travel', travel);
    const frames = TestAnimationFrames.make();
    const listening = new Set<symbol>();
    const goals = yield* Queue.unbounded<typeof Follow.Options.Type>();
    yield* Queue.offer(goals, first);
    yield* Follow.stream(node, first, Stream.fromQueue(goals)).pipe(
        Stream.runDrain,
        Effect.provideService(HtmlSubscription.AnimationFrames, {
            now: frames.now,
            listen: (listener) => {
                const stop = frames.listen(listener);
                const id = Symbol('listener');
                listening.add(id);
                return () => {
                    listening.delete(id);
                    stop();
                };
            },
        }),
        Effect.forkScoped({ startImmediately: true }),
    );
    yield* Effect.yieldNow;
    return {
        node,
        idle: () => listening.size === 0,
        fire: (delta: number) => Effect.sync(() => frames.fire(delta)),
        aim: (next: typeof Follow.Options.Type) => Effect.andThen(Queue.offer(goals, next), Effect.repeat(Effect.yieldNow, { times: 10 })),
        read: (name: string) => ({ value: Number.parseFloat(node.style.getPropertyValue(name)), velocity: Number.parseFloat(node.style.getPropertyValue(`${name}-velocity`)) }),
    };
});

const near = (actual: { readonly value: number; readonly velocity: number }, expected: { readonly value: number; readonly velocity: number }) => {
    assert.approximately(actual.value, expected.value, 1e-4);
    assert.approximately(actual.velocity, expected.velocity, 1e-2);
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'stands at its first goal, carries each value to its next one by a transition of its own, and rests there',
    Effect.fnUntraced(function* () {
        const { aim, fire, idle, read } = yield* follow({ values: { '--level': { to: 10 }, '--lean': { to: 0, transition: quick } }, transition: slow }, '1');
        assert.deepStrictEqual(
            [read('--level'), read('--lean')],
            [
                { value: 10, velocity: 0 },
                { value: 0, velocity: 0 },
            ],
        );
        yield* fire(16);
        assert.isTrue(idle());
        yield* aim({ values: { '--level': { to: 60 }, '--lean': { to: 1, transition: quick } }, transition: slow });
        yield* fire(80);
        near(read('--level'), critical({ from: 10, to: 60, velocity: 0, visual: 0.6 }, 0.08));
        near(read('--lean'), critical({ from: 0, to: 1, velocity: 0, visual: 0.1 }, 0.08));
        yield* fire(5000);

        assert.deepStrictEqual(
            [read('--level'), read('--lean')],
            [
                { value: 60, velocity: 0 },
                { value: 1, velocity: 0 },
            ],
        );
        assert.isTrue(idle());
    }),
);

it.effect(
    'turns back from where it is and at the speed it has, on a transition of another length',
    Effect.fnUntraced(function* () {
        const { aim, fire, read } = yield* follow({ values: { '--level': { to: 0 } }, transition: slow }, '1');
        yield* aim({ values: { '--level': { to: 100 } }, transition: slow });
        yield* fire(200);
        const passed = critical({ from: 0, to: 100, velocity: 0, visual: 0.6 }, 0.2);
        yield* aim({ values: { '--level': { to: 0 } }, transition: quick });
        near(read('--level'), passed);
        yield* fire(30);

        near(read('--level'), critical({ from: passed.value, to: 0, velocity: passed.velocity, visual: 0.1 }, 0.03));
    }),
);

it.effect(
    'passes the end of a cycle the short way, step after step',
    Effect.fnUntraced(function* () {
        const goals = [8, 9, 0, 1];
        const { aim, fire, read } = yield* follow({ values: { '--position': { to: 7, cycle: 10 } }, transition: quick }, '1');
        const reached = yield* Effect.forEach(goals, (to) =>
            aim({ values: { '--position': { to, cycle: 10 } }, transition: quick }).pipe(
                Effect.andThen(fire(5000)),
                Effect.map(() => read('--position').value),
            ),
        );

        assert.deepStrictEqual(reached, [8, 9, 10, 11]);
    }),
);

it.effect(
    'jumps to its goal in a region that reduces motion',
    Effect.fnUntraced(function* () {
        const { aim, read } = yield* follow({ values: { '--level': { to: 0 } }, transition: slow }, '0');
        yield* aim({ values: { '--level': { to: 100 } }, transition: slow });

        assert.deepStrictEqual(read('--level'), { value: 100, velocity: 0 });
    }),
);

it.effect(
    'takes back a value it is no longer given and leaves the others on their way',
    Effect.fnUntraced(function* () {
        const { aim, fire, node, read } = yield* follow({ values: { '--level': { to: 0 }, '--lean': { to: 0 } }, transition: slow }, '1');
        yield* aim({ values: { '--level': { to: 100 }, '--lean': { to: 1 } }, transition: slow });
        yield* fire(100);
        yield* aim({ values: { '--level': { to: 100 } }, transition: slow });
        yield* fire(100);

        assert.deepStrictEqual(
            Array.fromIterable(node.style).filter((name) => name.startsWith('--lean')),
            [],
        );
        near(read('--level'), critical({ from: 0, to: 100, velocity: 0, visual: 0.6 }, 0.2));
    }),
);

it.effect(
    'carries what a component states to its element, frame by frame',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(FollowCases.gauge);
        container.style.setProperty('--motion-travel', '1');
        const gauge = page.getByRole('meter', { name: 'Tank' }).element();
        const level = () => Number.parseFloat(getComputedStyle(gauge).getPropertyValue('--level'));
        assert.strictEqual(level(), 0);
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Fill' })));
        yield* Effect.promise(() => expect.poll(level, { interval: 5 }).toSatisfy((shown: number) => shown > 0 && shown < 1));
        yield* Effect.promise(() => expect.poll(level, { timeout: 5000 }).toBe(1));
    }),
);
