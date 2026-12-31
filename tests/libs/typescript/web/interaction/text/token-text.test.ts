import { assert, describe, it } from '@effect/vitest';
import { TokenText } from '@rasm/web-interaction/text/token-text';
import { Arbitrary, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeSync(TokenText.Markup);
const encode = Schema.encodeSync(TokenText.Markup);

// --- [FIXTURES] ------------------------------------------------------------------------

const ada = { type: 'person', value: 'ada', label: 'Ada' };
const plan = { type: 'file', value: String.raw`C:\plans (new)\A-101.pdf`, label: String.raw`A-101 [rev \ B]` };

const drafts = Schema.Union([Schema.Literals(['\\', '[@', '](', ')', '[@Ada](person:ada)', '\n', '\uFFFC']), Schema.String, Schema.toType(TokenText.Token)]).pipe(
    Arbitrary.schema,
    Arbitrary.array,
    Arbitrary.map((parts) => TokenText.of(...parts)),
);

// --- [TESTS] ---------------------------------------------------------------------------

describe('markup', () => {
    it('writes a token as a link, with the signs of a link inside it escaped', () => {
        assert.strictEqual(encode(TokenText.of('Ask ', ada, ' about ', plan, '.')), String.raw`Ask [@Ada](person:ada) about [@A-101 \[rev \\ B\]](file:C:\\plans \(new\)\\A-101.pdf).`);
    });

    it('keeps text a person wrote like a token as text', () => {
        const draft = TokenText.of('[@Ada](person:ada)');
        assert.deepStrictEqual(decode(encode(draft)), draft);
        assert.deepStrictEqual(decode('[@Ada](person:ada)'), TokenText.of(ada));
    });

    it.prop('gives back every draft it wrote', { draft: drafts }, ({ draft }) => {
        const again = decode(encode(draft));
        assert.strictEqual(again.text, draft.text);
        assert.deepStrictEqual(
            again.tokens,
            draft.tokens.map(({ type, value, label }) => ({ type, value, label })),
        );
    });
});

describe('edits', () => {
    const draft = TokenText.of('Ask ', ada, ' about ', plan);

    it('count a token as one place', () => {
        assert.strictEqual(draft.length, 13);
        assert.deepStrictEqual(draft.slice(4, 6), TokenText.of(ada, ' '));
        assert.deepStrictEqual(draft.replace({ start: 4, end: 5 }, TokenText.of('Bo')), TokenText.of('Ask Bo about ', plan));
        assert.strictEqual(draft.label, String.raw`Ask Ada about A-101 [rev \ B]`);
    });

    it('take no place holder and no carriage return from outside', () => {
        assert.deepStrictEqual(TokenText.of('one\r\ntwo\uFFFC'), TokenText.of('one\ntwo'));
    });

    it.each([
        { next: TokenText.of('Ask ', ada, ' again about ', plan), change: { start: 7, end: 7, inserted: TokenText.of('gain a') } },
        { next: TokenText.of('Ask ', { ...ada, label: 'Ada L.' }, ' about ', plan), change: { start: 4, end: 5, inserted: TokenText.of({ ...ada, label: 'Ada L.' }) } },
        { next: TokenText.of('Ask ', plan), change: { start: 4, end: 12, inserted: TokenText.of() } },
        { next: draft, change: { start: 13, end: 13, inserted: TokenText.of() } },
    ])('between two drafts are the smallest one: $change.start to $change.end', ({ next, change }) => {
        assert.deepStrictEqual(draft.change(next), change);
    });

    it.prop('found between two drafts lead from one to the other', { before: drafts, after: drafts }, ({ before, after }) => {
        const { start, end, inserted } = before.change(after);
        assert.deepStrictEqual(before.replace({ start, end }, inserted), after);
    });
});
