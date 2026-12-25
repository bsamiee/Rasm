import { assert, it } from '@effect/vitest';
import { Transition } from '@rasm/web-motion/transition';
import { MotionValue } from '@rasm/web-motion/value';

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
    const turned = MotionValue.make({ from: 0, to: 100, velocity: 0, since: 1000 }).toward(to, 1080, spring);

    [0, 20, 60, 140].forEach((elapsed) => {
        const { value, velocity } = turned.at(1080 + elapsed, spring);
        const expected = critical({ from: passed.value, to, velocity: passed.velocity }, elapsed / 1000);
        assert.approximately(value, expected.value, 1e-6);
        assert.approximately(velocity, expected.velocity, 1e-6);
    });
});

it('stays on its path when it is sent where it already goes', () => {
    const moving = MotionValue.make({ from: 0, to: 100, velocity: 0, since: 0 });

    assert.deepStrictEqual(moving.toward(100, 80, spring).at(120, spring), moving.at(120, spring));
});

it.each([0.001, 1, 1e9])('comes to rest over a distance of %d in the time its stylesheet takes', (distance) => {
    const { duration } = spring.timing();
    const moving = MotionValue.make({ from: 0, to: distance, velocity: 0, since: 0 });

    assert.isFalse(moving.at(duration - 1, spring).settled);
    assert.deepStrictEqual(moving.at(duration, spring), { value: distance, velocity: 0, settled: true });
});

it('reaches its target at once without a transition to follow, whatever its speed', () => {
    const moving = MotionValue.make({ from: 0, to: 100, velocity: 900, since: 0 });

    assert.deepStrictEqual(moving.at(0, Transition.instant), { value: 100, velocity: 0, settled: true });
});
