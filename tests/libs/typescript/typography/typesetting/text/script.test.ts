import { assert, it } from '@effect/vitest';
import { ScriptRun } from '@rasm/typography/text/script';
import { Span } from '@rasm/typography/text/span';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { text: 'Hello', code: 'Latn', spacing: 'other' },
    { text: 'Ελληνικά', code: 'Grek', spacing: 'other' },
    { text: 'שלום', code: 'Hebr', spacing: 'other' },
    { text: 'नमस्ते', code: 'Deva', spacing: 'other' },
    { text: 'مرحبا', code: 'Arab', spacing: 'cursive' },
    { text: 'ܫܠܡܐ', code: 'Syrc', spacing: 'cursive' },
    { text: 'ᠮᠣᠩᠭᠣᠯ', code: 'Mong', spacing: 'cursive' },
    { text: 'ߒߞߏ', code: 'Nkoo', spacing: 'cursive' },
    { text: 'ภาษา', code: 'Thai', spacing: 'clustered' },
    { text: 'ພາສາ', code: 'Laoo', spacing: 'clustered' },
    { text: 'ខ្មែរ', code: 'Khmr', spacing: 'clustered' },
    { text: 'မြန်မာ', code: 'Mymr', spacing: 'clustered' },
    { text: '漢字', code: 'Hani', spacing: 'block' },
    { text: 'ひらがな', code: 'Hira', spacing: 'block' },
    { text: 'カタカナ', code: 'Kana', spacing: 'block' },
    { text: '한글', code: 'Hang', spacing: 'block' },
    { text: 'ㄅㄆ', code: 'Bopo', spacing: 'block' },
    { text: 'ꆈꌠ', code: 'Yiii', spacing: 'block' },
] as const)('places $text in one $code run of the $spacing script category of CSS Text', ({ text, code, spacing }) => {
    assert.deepStrictEqual(ScriptRun.of(text), [ScriptRun.make({ span: Span.of(text), code, spacing })]);
});

it.each([
    {
        text: 'Hello (مرحبا) 東京 ภาษาไทย',
        runs: [
            { code: 'Latn', spacing: 'other', text: 'Hello (' },
            { code: 'Arab', spacing: 'cursive', text: 'مرحبا' },
            { code: 'Latn', spacing: 'other', text: ') ' },
            { code: 'Hani', spacing: 'block', text: '東京 ' },
            { code: 'Thai', spacing: 'clustered', text: 'ภาษาไทย' },
        ],
    },
    {
        text: '(مرحبا) abc',
        runs: [
            { code: 'Arab', spacing: 'cursive', text: '(مرحبا) ' },
            { code: 'Latn', spacing: 'other', text: 'abc' },
        ],
    },
    { text: '123', runs: [{ code: 'Zyyy', spacing: 'other', text: '123' }] },
    { text: 'ラーメン', runs: [{ code: 'Kana', spacing: 'block', text: 'ラーメン' }] },
    { text: 'नमस्ते।', runs: [{ code: 'Deva', spacing: 'other', text: 'नमस्ते।' }] },
    {
        text: '東京です',
        runs: [
            { code: 'Hani', spacing: 'block', text: '東京' },
            { code: 'Hira', spacing: 'block', text: 'です' },
        ],
    },
    {
        text: 'abＡＢcd',
        runs: [
            { code: 'Latn', spacing: 'other', text: 'ab' },
            { code: 'Latn', spacing: 'block', text: 'ＡＢ' },
            { code: 'Latn', spacing: 'other', text: 'cd' },
        ],
    },
])('splits $text into script runs, common characters joining their run and closing brackets their opener (UAX #24)', ({ text, runs }) => {
    assert.deepStrictEqual(
        ScriptRun.of(text).map(({ code, spacing, span }) => ({ code, spacing, text: span.slice(text) })),
        runs,
    );
});

it('reports the script runs of a span as offsets into the whole text', () => {
    assert.deepStrictEqual(
        ScriptRun.of('abc مرحبا', Span.make({ start: 2, end: 6 })).map(({ code, spacing, span: { start, end } }) => ({ code, spacing, start, end })),
        [
            { code: 'Latn', spacing: 'other', start: 2, end: 4 },
            { code: 'Arab', spacing: 'cursive', start: 4, end: 6 },
        ],
    );
});
