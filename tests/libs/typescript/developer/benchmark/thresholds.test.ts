import { assert, describe, it } from '@effect/vitest';
import { Thresholds } from '@rasm/benchmark/thresholds';

// --- [TESTS] ---------------------------------------------------------------------------

describe(Thresholds, () => {
    it.each([
        { planned: 'one timing test', options: {}, tests: { timing: 1 }, pairs: 6 },
        { planned: 'two timing tests', options: {}, tests: { timing: 2 }, pairs: 7 },
        { planned: '51 timing tests', options: {}, tests: { timing: 51 }, pairs: 11 },
        { planned: '85 sampled counts', options: {}, tests: { sampled: 85 }, pairs: 7 },
        { planned: 'one sampled count and no floor', options: { minPairs: 1 }, tests: { sampled: 1 }, pairs: 4 },
        { planned: '85 sampled counts of three processes a round and no floor', options: { minPairs: 1 }, tests: { sampled: 85, observations: 3 }, pairs: 3 },
        { planned: 'a floor above what one test needs', options: { minPairs: 14 }, tests: { timing: 1 }, pairs: 14 },
        { planned: 'exact counts alone, whatever the floor', options: { minPairs: 14 }, tests: {}, pairs: 1 },
    ])('needs $pairs pairs for $planned', ({ options, tests, pairs }) => {
        assert.strictEqual(new Thresholds(options).pairs(tests), pairs);
    });
});
