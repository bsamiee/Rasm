import { assert, it } from '@effect/vitest';
import { ParagraphStyle } from '@rasm/typesetting/style/paragraph';
import { Effect, Option, SchemaIssue, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const standardSchemaFailure = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [FIXTURES] ------------------------------------------------------------------------

const JUSTIFICATION_RANGES = { word: { min: 0.75, desired: 1, max: 1.5 }, letter: { min: -0.02, desired: 0, max: 0.05 }, glyph: { min: 0.9, desired: 1, max: 1.1 } } as const;

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { alignment: { _tag: 'Aligned', side: 'left' }, direction: 'LTR', last: false, single: false, expected: 'start' },
    { alignment: { _tag: 'Aligned', side: 'left' }, direction: 'RTL', last: false, single: false, expected: 'end' },
    { alignment: { _tag: 'Aligned', side: 'right' }, direction: 'RTL', last: false, single: false, expected: 'start' },
    { alignment: { _tag: 'Aligned', side: 'start' }, direction: 'RTL', last: true, single: true, expected: 'start' },
    { alignment: { _tag: 'Justified', last: 'start', single: 'justified' }, direction: 'LTR', last: false, single: false, expected: 'justified' },
    { alignment: { _tag: 'Justified', last: 'start', single: 'justified' }, direction: 'LTR', last: true, single: false, expected: 'start' },
    { alignment: { _tag: 'Justified', last: 'left', single: 'justified' }, direction: 'RTL', last: true, single: false, expected: 'end' },
    { alignment: { _tag: 'Justified', last: 'start', single: 'center' }, direction: 'LTR', last: false, single: true, expected: 'center' },
    { alignment: { _tag: 'Justified', last: 'justified', single: 'end' }, direction: 'LTR', last: true, single: true, expected: 'end' },
    { alignment: { _tag: 'Justified', last: 'center', single: 'end' }, direction: 'LTR', last: true, single: true, expected: 'center' },
] as const)('aligns a $direction line of a $alignment._tag paragraph, last $last and single word $single, to $expected as CSS Text 3 text-align and text-align-last read left and right by direction', ({ alignment, direction, last, single, expected }) => {
    assert.strictEqual(ParagraphStyle.make({ alignment }).lineAlignment({ direction, last, single }), expected);
});

it.each([
    { alignment: { _tag: 'Aligned', side: 'center' }, used: { spacing: { word: { min: 1, desired: 1, max: 1 }, letter: { min: 0, desired: 0, max: 0 }, glyph: { min: 1, desired: 1, max: 1 } }, ligatures: [] } },
    { alignment: { _tag: 'Justified', last: 'start', single: 'justified' }, used: { spacing: JUSTIFICATION_RANGES, ligatures: ['dlig'] } },
] as const)('spends spacing ranges and ligature substitutions on a $alignment._tag paragraph only when it is justified', ({ alignment, used }) => {
    assert.deepStrictEqual(Struct.pick(ParagraphStyle.make({ alignment, spacing: JUSTIFICATION_RANGES, ligatures: ['dlig'] }).used(), ['spacing', 'ligatures']), used);
});

it.effect(
    'overlays a change on a paragraph style, merging each spacing axis and indent field it names over the ones it omits',
    Effect.fnUntraced(function* () {
        const merged = yield* ParagraphStyle.make({ spacing: { word: { min: 0.75, desired: 1, max: 1.5 } }, indent: { first: 12 } }).merge({ spacing: { word: { min: 0.5 }, letter: { max: 0.05 } }, indent: { start: 6 }, direction: Option.some('RTL') });
        assert.deepStrictEqual(merged, ParagraphStyle.make({ direction: Option.some('RTL'), spacing: { word: { min: 0.5, desired: 1, max: 1.5 }, letter: { min: 0, desired: 0, max: 0.05 } }, indent: { first: 12, start: 6 } }));
    }),
);

it.effect(
    'refuses a merged word spacing maximum below the desired spacing it inherits',
    Effect.fnUntraced(function* () {
        const error = yield* Effect.flip(ParagraphStyle.make({ spacing: { word: { min: 0.75, desired: 1, max: 1.5 } } }).merge({ spacing: { word: { max: 0.9 } } }));
        assert.deepStrictEqual(standardSchemaFailure(error.issue).issues, [{ path: ['spacing', 'word'], message: 'Expected min <= desired <= max' }]);
    }),
);

it.effect.each([
    { valid: { spacing: { glyph: { min: 0.5, desired: 1, max: 1 } } }, invalid: { spacing: { glyph: { min: 0, desired: 1, max: 1 } } }, issues: [{ path: ['spacing'], message: 'Expected glyph.min > 0' }] },
    { valid: { kashida: { _tag: 'Tatweel', lower: 3, upper: 3 } }, invalid: { kashida: { _tag: 'Tatweel', lower: 4, upper: 3 } }, issues: [{ path: ['kashida'], message: 'Expected lower <= upper' }] },
    { valid: { tabs: { stops: [{ position: 48 }, { position: 49 }] } }, invalid: { tabs: { stops: [{ position: 48 }, { position: 48 }] } }, issues: [{ path: ['tabs', 'stops'], message: 'Expected stop positions ascending' }] },
    {
        valid: { tabs: { stops: [{ position: 48, alignment: { _tag: 'Character', character: 'e\u0301' } }] } },
        invalid: { tabs: { stops: [{ position: 48, alignment: { _tag: 'Character', character: '.,' } }] } },
        issues: [{ path: ['tabs', 'stops', 0, 'alignment', 'character'], message: 'Expected one grapheme cluster' }],
    },
] as const)(
    'refuses a paragraph style at $issues.0.path whose nearest neighbor passes: $issues.0.message',
    Effect.fnUntraced(function* ({ valid, invalid, issues }) {
        yield* ParagraphStyle.makeEffect(valid);
        assert.deepStrictEqual(standardSchemaFailure(yield* Effect.flip(ParagraphStyle.makeEffect(invalid))).issues, issues);
    }),
);
