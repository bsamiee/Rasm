import { assert, it } from '@effect/vitest';
import { Transition } from '@rasm/web-motion/transition';
import { MotionValue } from '@rasm/web-motion/value';
import { Array, Function } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const spring = Transition.spring('300 millis');

const omega = (2 * Math.PI) / (0.3 * 1.2);

const critical = ({ from, to, velocity }: { readonly from: number; readonly to: number; readonly velocity: number }, seconds: number) => {
    const offset = from - to;
    const rate = velocity + omega * offset;
    const decay = Math.exp(-omega * seconds);
    return { value: to + (offset + rate * seconds) * decay, velocity: (rate - omega * (offset + rate * seconds)) * decay };
};

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { change: 'a target further on', to: 300 },
    { change: 'the place it came from', to: 0 },
    { change: 'the place it is passing', to: critical({ from: 0, to: 100, velocity: 0 }, 0.08).value },
])('keeps its place and speed on its way to $change', ({ to }) => {
    const passed = critical({ from: 0, to: 100, velocity: 0 }, 0.08);
    const turned = MotionValue.make({ from: 0, to: 100, velocity: 0, startTime: 1000, transition: spring }).retarget(to, 1080, spring);

    [0, 20, 60, 140].forEach((elapsed) => {
        const { value, velocity } = turned.sample(1080 + elapsed);
        const expected = critical({ from: passed.value, to, velocity: passed.velocity }, elapsed / 1000);
        assert.approximately(value, expected.value, 1e-6);
        assert.approximately(velocity, expected.velocity, 1e-6);
    });
});

it('stays on its path when it is sent where it already goes', () => {
    const moving = MotionValue.make({ from: 0, to: 100, velocity: 0, startTime: 0, transition: spring });

    assert.deepStrictEqual(moving.retarget(100, 80, spring).sample(120), moving.sample(120));
});

it.each([0.001, 1, 1e9])('comes to rest over a distance of %d in the time its stylesheet takes', (distance) => {
    const { duration } = spring.timing();
    const moving = MotionValue.make({ from: 0, to: distance, velocity: 0, startTime: 0, transition: spring });

    assert.isFalse(moving.sample(duration - 1).settled);
    assert.deepStrictEqual(moving.sample(duration), { value: distance, velocity: 0, settled: true });
});

it('reaches its target at once without a transition to follow, whatever its speed', () => {
    const moving = MotionValue.make({ from: 0, to: 100, velocity: 900, startTime: 0, transition: Transition.instant });

    assert.deepStrictEqual(moving.sample(0), { value: 100, velocity: 0, settled: true });
});

it.each([
    { response: 0.5, leads: 'runs ahead of' },
    { response: -0.4, leads: 'pulls back from' },
])('$leads a target by the share of its jump that becomes speed at once', ({ response }) => {
    const stiffness = 309.5;
    const damping = 22.9;
    const transition = Transition.make({ curve: { _tag: 'Physical', stiffness, damping, mass: 1 } });
    const following = MotionValue.rest(0).retarget(100, 0, transition, { response });
    const step = 1e-5;
    const integrated = Array.scan(Array.makeBy(20_000, Function.identity), { value: 0, velocity: (response * 100 * damping) / 2 }, ({ value, velocity }) => {
        const next = velocity + (stiffness * (100 - value) - damping * velocity) * step;
        return { value: value + next * step, velocity: next };
    });

    [0, 2000, 6000, 12_000, 20_000].forEach((at) => {
        assert.approximately(following.sample(at * step * 1000).value, Array.getUnsafe(integrated, at).value, 0.1);
    });
});
