import { assert, it } from '@effect/vitest';
import { Breaks } from '@rasm/typography/text/breaks';
import { Span } from '@rasm/typography/text/span';
import { Effect, Option, Struct } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'handles manual soft hyphens and Liang hyphenation across NFD marks',
    Effect.fnUntraced(function* () {
        const softText = 'hy\u{AD}phen';
        const noneBreaks = yield* Breaks.of(softText, { lineBreak: { strictness: 'Normal', words: 'Normal' }, hyphens: 'none' }, [{ span: Span.of(softText), language: Option.some('en') }]);
        const manualBreaks = yield* Breaks.of(softText, { lineBreak: { strictness: 'Normal', words: 'Normal' }, hyphens: 'manual' }, [{ span: Span.of(softText), language: Option.some('en') }]);
        assert.isFalse(noneBreaks.breaks.some(Breaks.Break.$is('Hyphenation')));
        assert.isTrue(manualBreaks.breaks.some((point) => Breaks.Break.$is('Hyphenation')(point) && point.explicit && point.offset === 3));

        const autoText = 'repre\u{0301}sentation';
        const autoBreaks = yield* Breaks.of(autoText, { lineBreak: { strictness: 'Normal', words: 'Normal' }, hyphens: 'auto' }, [{ span: Span.of(autoText), language: Option.some('fr') }]);
        const hyphenOffsets = autoBreaks.breaks.filter(Breaks.Break.$is('Hyphenation')).map(Struct.get('offset'));
        assert.isAbove(hyphenOffsets.length, 0);
        const nfc = autoText.normalize('NFC');
        const normalized = yield* Breaks.of(nfc, { lineBreak: { strictness: 'Normal', words: 'Normal' }, hyphens: 'auto' }, [{ span: Span.of(nfc), language: Option.some('fr') }]);
        const normalizedOffsets = normalized.breaks.filter(Breaks.Break.$is('Hyphenation')).map(Struct.get('offset'));
        assert.deepStrictEqual(
            hyphenOffsets,
            normalizedOffsets.map((at) => (at <= 4 ? at : at + 1)),
        );
    }),
);
