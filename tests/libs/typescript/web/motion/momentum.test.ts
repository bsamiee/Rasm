import { assert, it } from '@effect/vitest';
import { Momentum } from '@rasm/web-motion/momentum';
import { Duration } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { throws: 'slow', velocity: -500, seconds: 0.5, distance: -62.5 },
    { throws: 'fast, held to the longest time', velocity: 4000, seconds: 2, distance: 2000 },
    { throws: 'still', velocity: 0, seconds: 0, distance: 0 },
])('tells where a $throws glide ends before it moves', ({ velocity, seconds, distance }) => {
    const glide = Momentum.make({ velocity });

    assert.deepStrictEqual([Duration.toSeconds(glide.duration), glide.distance, glide.at(glide.duration)], [seconds, distance, { offset: distance, velocity: 0, settled: true }]);
});

it.each([
    { landing: 'further than it would glide', distance: 900 },
    { landing: 'short of where it would glide', distance: 40 },
    { landing: 'behind it', distance: -120 },
    { landing: 'where it is', distance: 0 },
])('leaves the hand at its speed and lands $landing', ({ distance }) => {
    const glide = Momentum.make({ velocity: 1200, landing: distance, shortest: Duration.millis(300) });
    const step = Duration.micros(10n);

    assert.approximately(glide.at(step).offset / Duration.toSeconds(step), 1200, 1);
    assert.approximately(glide.at(0).velocity, 1200, 1e-9);
    assert.strictEqual(glide.at(glide.duration).offset, distance);
});

it('gives its speed as the slope of its path', () => {
    const glide = Momentum.make({ velocity: 1200, landing: -120, shortest: Duration.millis(300) });

    [30, 100, 170, 240].forEach((millis) => {
        const slope = (glide.at(millis + 0.01).offset - glide.at(millis - 0.01).offset) / 2e-5;
        assert.approximately(glide.at(millis).velocity, slope, 0.01);
    });
});

it.each([
    { path: 'a frame for each sixtieth of a second', glide: Momentum.make({ velocity: 500 }), count: 31, last: 62.5 },
    { path: 'its landing alone where it takes no time', glide: Momentum.make({ velocity: 0, landing: 80 }), count: 1, last: 80 },
])('draws $path', ({ glide, count, last }) => {
    assert.deepStrictEqual([glide.offsets.length, glide.offsets.at(-1)], [count, last]);
});
