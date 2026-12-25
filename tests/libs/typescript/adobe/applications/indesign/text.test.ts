import { assert } from '@effect/vitest';
import { InDesign } from '@rasm/indesign/application';
import { InDesignText } from '@rasm/indesign/text';
import { Array, Effect, Formatter, Option } from 'effect';
import { vi } from 'vitest';
import { FakeInDesign } from '#/fake-indesign';

// --- [FIXTURES] ------------------------------------------------------------------------

const sampleText = (characters: readonly (readonly [string, number])[], gaps: readonly (readonly [string, number])[]) => {
    const glyphs = characters.map(([contents, advance]) => ({ contents, horizontalOffset: 10, endHorizontalOffset: 10 + advance }));
    const insertions = gaps.map(([kerningMethod, kerningValue], index) => FakeInDesign.domObject('InsertionPoint', `/story[0]/insertionPoint[${index}]`, { kerningMethod, kerningValue }));
    const story = { characters: FakeInDesign.collection(glyphs), insertionPoints: { ...FakeInDesign.collection(insertions), everyItem: () => ({ kerningMethod: gaps.map(([method]) => method) }) } };
    const runs = [
        FakeInDesign.domObject('TextStyleRange', '/story[0]/textStyleRange[0]', { pointSize: 10, tracking: -5, baselineShift: 2, xOffsetDiacritic: 50, yOffsetDiacritic: -100 }),
        FakeInDesign.domObject('TextStyleRange', '/story[0]/textStyleRange[1]', { pointSize: 20, tracking: 17, baselineShift: -6, xOffsetDiacritic: -25, yOffsetDiacritic: 300 }),
    ];
    const text = FakeInDesign.domObject('Text', '/story[0]/text[0]', { parentTextFrames: [], textStyleRanges: FakeInDesign.collection(runs), insertionPoints: { lastItem: () => ({ parent: story, index: characters.length }) } });
    return { text: Option.liftPredicate(text, InDesign.is.Text).pipe(Option.getOrThrow), runs, insertions };
};

// --- [TESTS] ---------------------------------------------------------------------------

FakeInDesign.suite('InDesignText', (it) => {
    it.effect(
        'adds tracking and mark offsets in thousandths of an em to each run, and baseline shift in points of its size',
        Effect.fnUntraced(function* () {
            const { text, runs } = sampleText([], []);
            assert.sameMembers(yield* new InDesignText({ text }).adjust({ tracking: 0.025, baselineShift: 0.3, marks: { x: -0.075, y: 0.02 } }), ['tracking', 'baselineShift', 'xOffsetDiacritic', 'yOffsetDiacritic']);
            assert.deepStrictEqual(
                runs.map(({ tracking, baselineShift, xOffsetDiacritic, yOffsetDiacritic }) => [tracking, baselineShift, xOffsetDiacritic, yOffsetDiacritic]),
                [
                    [20, 5, -25, -80],
                    [42, 0, -100, 320],
                ],
            );
        }),
    );

    it.effect.each([
        {
            last: 'a left-to-right letter',
            glyphs: [
                ['a', 4],
                ['b', 5],
            ],
            expected: [0, 0, 65],
        },
        {
            last: 'a right-to-left letter',
            glyphs: [
                ['ب', -4],
                ['ت', -5],
            ],
            expected: [0, 0, 65],
        },
        {
            last: 'a separator',
            glyphs: [
                ['a', 4],
                [' ', 3],
            ],
            expected: [0, 0, 65],
        },
        {
            last: 'a letter after a default ignorable',
            glyphs: [
                ['\u200C', 0],
                ['b', 5],
            ],
            expected: [0, 0, 65],
        },
        {
            last: 'a letter after a zero-width letter',
            glyphs: [
                ['a', 0],
                ['b', 5],
            ],
            expected: [0, 40, 25],
        },
        {
            last: 'a left-to-right combining mark',
            glyphs: [
                ['a', 5],
                ['\u0301', 1],
            ],
            expected: [0, 40, 25],
        },
    ] as const)(
        'adds kerning in thousandths of an em to the gap its base ends after $last',
        Effect.fnUntraced(function* ({ glyphs, expected }) {
            const { text, insertions } = sampleText(glyphs, [
                ['Manual', 0],
                ['Manual', 0],
                ['Manual', 25],
            ]);
            assert.deepStrictEqual(yield* new InDesignText({ text }).adjust({ kerning: 0.04 }), ['kerningValue']);
            assert.deepStrictEqual(
                insertions.map(({ kerningValue }) => kerningValue),
                [...expected],
            );
        }),
    );

    it.effect.each([
        {
            last: 'a right-to-left combining mark',
            glyphs: [
                ['ب', -3],
                ['\u0650', -1],
            ],
        },
        {
            last: 'a zero-width final mark',
            glyphs: [
                ['a', 4],
                ['\u0301', 0],
            ],
        },
        { last: 'a mark with no base', glyphs: [['\u0301', 2]] },
        { last: 'nothing', glyphs: [] },
    ] as const)(
        'refuses to kern text ending in $last, where the gap is ambiguous',
        Effect.fnUntraced(function* ({ glyphs }) {
            const { text } = sampleText(glyphs, []);
            assert.include(yield* Effect.flip(new InDesignText({ text }).adjust({ kerning: 0.01 })), { _tag: 'SearchError', subject: 'kerned gap' });
        }),
    );

    it.effect(
        'carries nonzero metrics and optical kerning back to the nearest manual gap',
        Effect.fnUntraced(function* () {
            const { text, insertions } = sampleText(
                [
                    ['a', 3],
                    ['b', 4],
                    ['c', 6],
                    ['d', 5],
                ],
                [
                    ['Manual', 0],
                    ['Metrics', 12],
                    ['Manual', 8],
                    ['Optical', -17],
                    ['Metrics', 30],
                ],
            );
            const writes = insertions.map((point) => {
                const write = vi.fn<(value: number) => void>();
                const { kerningValue } = point;
                Object.defineProperty(point, 'kerningValue', { get: () => write.mock.lastCall?.[0] ?? kerningValue, set: write });
                return write;
            });
            yield* new InDesignText({ text }).adjust({ kerning: -0.05 });
            assert.deepStrictEqual(
                writes.map(({ mock }) => mock.calls.flat()),
                [[], [], [], [-17], [-20]],
            );
        }),
    );

    it.effect(
        'refuses to kern text defaults, and writes no tracking',
        Effect.fnUntraced(function* () {
            const defaults = Option.liftPredicate(FakeInDesign.domObject('TextDefault', '/', { pointSize: 12, tracking: 8, baselineShift: 0, xOffsetDiacritic: 0, yOffsetDiacritic: 0 }), InDesign.is.TextDefault).pipe(Option.getOrThrow);
            assert.include(yield* Effect.flip(new InDesignText({ text: defaults }).adjust({ kerning: 0.01, tracking: 0.02 })), { _tag: 'SearchError', subject: 'text range' });
            assert.strictEqual(defaults.tracking, 8);
        }),
    );

    it.effect(
        'reads the keyboard increments as em, the baseline shift over the size of the first run',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            Object.assign(app, { textPreferences: { kerningKeyIncrement: 25, baselineShiftKeyIncrement: 3 } });
            assert.deepStrictEqual(yield* new InDesignText({ text: sampleText([], []).text }).increments(), { kerning: 0.025, baselineShift: 0.3 });
        }),
    );

    it.effect(
        'takes the text of the one selected frame, and refuses a selection of two',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const { text } = sampleText([], []);
            const frame = FakeInDesign.domObject('TextFrame', '/textFrame[0]', { texts: FakeInDesign.collection([text]) });
            Object.assign(app, { windows: { length: 1 }, selection: [frame] });
            assert.strictEqual((yield* InDesignText.selected).text, text);
            Object.assign(app, { selection: [frame, text] });
            assert.strictEqual((yield* Effect.flip(InDesignText.selected)).reason._tag, 'Ambiguous');
        }),
    );

    it.effect(
        'lists the grammar issues inside its range alone, corrects the last first, and refuses an issue the text no longer has and a check InDesign leaves out',
        Effect.fnUntraced(function* () {
            const story = { text: 'He go home. Their is two mistake.' };
            const mistakes = [
                ['go', 'goes'],
                ['Their is', 'There are'],
                ['mistake.', 'mistakes.'],
            ] as const;
            const find = () => mistakes.flatMap(([foundText, right]) => (story.text.includes(foundText) ? [{ startIndex: story.text.indexOf(foundText), foundText, suggestions: ['?', right] }] : []));
            const range = FakeInDesign.domObject('Text', '/story[0]/text[12]', {
                parentTextFrames: [],
                index: 12,
                length: 21,
                checkGrammar: () => Formatter.formatJson(find()),
                applyGrammarFix: (startIndex: number, suggestion: number) => {
                    const issue = find().find((each) => each.startIndex === startIndex);
                    story.text = `${story.text.slice(0, startIndex)}${issue?.suggestions[suggestion]}${story.text.slice(startIndex + (issue?.foundText.length ?? 0))}`;
                    return 1;
                },
            });
            const text = Option.liftPredicate(range, InDesign.is.Text).pipe(
                Option.map((textRange) => new InDesignText({ text: textRange })),
                Option.getOrThrow,
            );
            const issues = yield* text.grammar();
            assert.deepStrictEqual(
                Array.map(issues, ({ foundText }) => foundText),
                ['Their is', 'mistake.'],
            );
            yield* text.correct(Array.map(issues, ({ startIndex, foundText }) => ({ startIndex, foundText, suggestion: 1 })));
            assert.strictEqual(story.text, 'He go home. There are two mistakes.');
            assert.include(yield* Effect.flip(text.correct([{ startIndex: 12, foundText: 'Their is' }])), { _tag: 'SearchError', subject: 'grammar issue' });
            const { app } = yield* InDesign;
            Object.defineProperty(app, 'grammarCheckPreference', {
                configurable: true,
                get: () => {
                    throw new Error('Error No.1');
                },
            });
            assert.include((yield* Effect.flip(text.grammar())).message, 'installation leaves out');
        }),
    );

    it.effect(
        'refuses a grammar check InDesign is too old for, by the version that has it',
        Effect.fnUntraced(function* () {
            const failed = yield* Effect.flip(new InDesignText({ text: sampleText([], []).text }).grammar());
            assert.include(failed.message, 'version 22');
        }),
    );
});
