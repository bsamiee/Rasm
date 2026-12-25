import { createRequire } from 'node:module';
import { assert, it } from '@effect/vitest';
import { Corpus } from '@rasm/quran/corpus';
import { QuranError } from '@rasm/quran/errors';
import { Effect } from 'effect';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const RULES = createRequire(import.meta.resolve('@rasm/quran/corpus')).resolve('@quran.ws/tajweed-rules');

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'finds the rulings of a verse once its rules load, after a load that failed',
    Effect.fnUntraced(function* () {
        const corpus = yield* Corpus.decode({ _tag: 'Mushaf', pages: false });
        vi.doMock(RULES, () => {
            throw new Error('offline');
        });
        const failure = yield* Effect.flip(corpus.tajweed([112, 1], { only: ['qalqalah'] }));
        assert.instanceOf(failure, QuranError);
        assert.deepInclude(failure, { reason: { _tag: 'Unreadable' }, subject: 'tajweed rules' });
        vi.doUnmock(RULES);
        assert.lengthOf(yield* corpus.tajweed([112, 1], { only: ['qalqalah'] }), 1);
    }),
);
