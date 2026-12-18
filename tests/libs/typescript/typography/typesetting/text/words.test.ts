import { assert, it } from '@effect/vitest';
import { Span } from '@rasm/typography/text/span';
import { Words } from '@rasm/typography/text/words';
import { Effect, Option } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'loads SEA dictionaries lazily and segments Thai words',
    Effect.fnUntraced(function* () {
        const latinDict = yield* Words.dictionaries('Hello world');
        const thaiDict = yield* Words.dictionaries('ภาษาไทยง่ายนิดเดียว');
        assert.isTrue(Option.isNone(latinDict));
        assert.isTrue(Option.isSome(thaiDict));

        const thaiWords = Words.of('ภาษาไทยง่ายนิดเดียว', [{ span: Span.of('ภาษาไทยง่ายนิดเดียว'), language: Option.some('th') }], thaiDict);
        assert.deepStrictEqual(
            thaiWords.words.map(({ span }) => span.slice(thaiWords.text)),
            ['ภาษา', 'ไทย', 'ง่าย', 'นิด', 'เดียว'],
        );
    }),
);
