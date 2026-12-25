import { assert, describe, it } from '@effect/vitest';
import { Thresholds } from '@rasm/benchmark/thresholds';
import { Array } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(Thresholds, () => {
    it.each([
        { planned: 'one timing test', tests: { timing: 1 }, pairs: 6 },
        { planned: 'two timing tests', tests: { timing: 2 }, pairs: 7 },
        { planned: '51 timing tests', tests: { timing: 51 }, pairs: 11 },
        { planned: 'one sampled count', tests: { sampled: 1 }, pairs: 4 },
        { planned: '85 sampled counts', tests: { sampled: 85 }, pairs: 7 },
        { planned: '85 sampled counts of three processes a round', tests: { sampled: 85, observations: 3 }, pairs: 3 },
        { planned: 'no test', tests: {}, pairs: 1 },
    ])('needs $pairs pairs for $planned', ({ tests, pairs }) => {
        assert.strictEqual(new Thresholds({}).pairs(tests), pairs);
    });

    it('judges a tail from 100 samples in every round, and none where its ratio is 0', () => {
        const rounds = (...sizes: readonly number[]) => sizes.map((size) => Array.replicate(1, size));

        assert.deepStrictEqual([new Thresholds({}).hasTail(rounds(100, 100)), new Thresholds({}).hasTail(rounds(100, 99)), new Thresholds({ tailRatio: 0 }).hasTail(rounds(100, 100))], [true, false, false]);
    });
});
