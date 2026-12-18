import { assert, it } from '@effect/vitest';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { Effect } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'merges alignment overrides and resolves lineAlignment for body, last, and single lines',
    Effect.fnUntraced(function* () {
        const merged = yield* ParagraphStyle.merge(ParagraphStyle.make({}), { alignment: { _tag: 'Justified', last: 'center', single: 'end' }, hyphens: 'auto' });
        assert.strictEqual(merged.lineAlignment({ direction: 'LTR', single: false, last: false }), 'justified');
        assert.strictEqual(merged.lineAlignment({ direction: 'LTR', single: false, last: true }), 'center');
        assert.strictEqual(merged.lineAlignment({ direction: 'LTR', single: true, last: false }), 'end');
    }),
);
