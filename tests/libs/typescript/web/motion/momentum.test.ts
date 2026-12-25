import { assert, it } from '@effect/vitest';
import { Momentum } from '@rasm/web-motion/momentum';
import { Array, Duration } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { throws: 'slow', velocity: -500, seconds: 0.5, distance: -62.5 },
    { throws: 'fast, held to the longest time', velocity: 4000, seconds: 2, distance: 2000 },
    { throws: 'still', velocity: 0, seconds: 0, distance: 0 },
])('tells where a $throws glide ends before it moves', ({ velocity, seconds, distance }) => {
    const glide = Momentum.make({ velocity });

    assert.deepStrictEqual([Duration.toSeconds(glide.duration), glide.distance, glide.sample(glide.duration)], [seconds, distance, { offset: distance, velocity: 0, settled: true }]);
});

it.each([
    { landing: 'further than it would glide', distance: 900 },
    { landing: 'short of where it would glide', distance: 40 },
    { landing: 'behind it', distance: -120 },
    { landing: 'where it is', distance: 0 },
])('leaves the hand at its speed and lands $landing', ({ distance }) => {
    const glide = Momentum.make({ velocity: 1200, targetDistance: distance, minimumDuration: Duration.millis(300) });
    const step = Duration.micros(10n);

    assert.approximately(glide.sample(step).offset / Duration.toSeconds(step), 1200, 1);
    assert.approximately(glide.sample(0).velocity, 1200, 1e-9);
    assert.strictEqual(glide.sample(glide.duration).offset, distance);
});

it('gives its speed as the slope of its path', () => {
    const glide = Momentum.make({ velocity: 1200, targetDistance: -120, minimumDuration: Duration.millis(300) });

    [30, 100, 170, 240].forEach((millis) => {
        const slope = (glide.sample(millis + 0.01).offset - glide.sample(millis - 0.01).offset) / 2e-5;
        assert.approximately(glide.sample(millis).velocity, slope, 0.01);
    });
});

it.each([
    { path: 'a throw', glide: Momentum.make({ velocity: 1800 }), over: undefined },
    { path: 'a throw that turns back', glide: Momentum.make({ velocity: 1200, targetDistance: -120, minimumDuration: Duration.millis(300) }), over: undefined },
    { path: 'a throw beside one that takes longer', glide: Momentum.make({ velocity: -500 }), over: Duration.seconds(2) },
    { path: 'a move that takes no time', glide: Momentum.make({ velocity: 0, targetDistance: 80 }), over: undefined },
])('draws $path within half a pixel by straight lines, and ends on its landing', ({ glide, over = glide.duration }) => {
    const drawn = glide.offsets(over);
    const span = Duration.toMillis(over);

    Array.makeBy(400, (at) => at / 400).forEach((share) => {
        const from = Math.floor(share * (drawn.length - 1));
        const [low = 0, high = low] = drawn.slice(from, from + 2);
        assert.approximately(low + (high - low) * (share * (drawn.length - 1) - from), glide.sample(share * span).offset, 0.5);
    });
    assert.strictEqual(drawn.at(-1), glide.distance);
});
