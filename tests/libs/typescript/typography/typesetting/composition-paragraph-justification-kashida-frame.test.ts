import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { assert, describe, it } from '@effect/vitest';
import { Caret } from '@rasm/typography/composition/caret';
import { Decoration } from '@rasm/typography/composition/decoration';
import { Formula } from '@rasm/typography/composition/formula';
import { Frame } from '@rasm/typography/composition/frame';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { Ruby } from '@rasm/typography/composition/ruby';
import { TextPath } from '@rasm/typography/composition/text-path';
import { Verse } from '@rasm/typography/composition/verse';
import { TypographyError } from '@rasm/typography/errors';
import { Face } from '@rasm/typography/font/face';
import { MathTable } from '@rasm/typography/font/math';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { BidiInfo } from '@rasm/typography/text/bidi';
import { Span } from '@rasm/typography/text/span';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Array, Effect, Layer, Number, Option, Order, Schema, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { MathConstant } from 'harfbuzzjs/constants';
import { SyntheticFont } from '#/synthetic-font';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REQUIRE = createRequire(import.meta.url);
const INTER_WOFF2 = readFileSync(REQUIRE.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2'));
const GOOGLE_SANS_WOFF2 = readFileSync(REQUIRE.resolve('@fontsource-variable/google-sans-flex/files/google-sans-flex-latin-full-normal.woff2'));
const FACE_LAYER = Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto);
const PROSE = 'Typography is the art and technique of arranging type to make written language legible, readable, and appealing when displayed.';

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeParagraph = (text: string, face: Face, options: { readonly paragraph?: ParagraphStyle; readonly character?: CharacterStyle } = {}) =>
    Paragraph.of(text, options.paragraph ?? ParagraphStyle.make({}), [
        Paragraph.Styled.Text({
            span: Span.of(text),
            style: options.character ?? CharacterStyle.make({ size: 16, language: Option.some('en') }),
            font: FontStack.of([face]),
        }),
    ]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/typography Paragraph, Justification, Kashida, Frame, Caret, Decoration, Ruby, TextPath, Verse, and Formula', () => {
    it.layer(FACE_LAYER, { excludeTestServices: true })('composition and layout pipeline', (methods) => {
        methods.effect.each([
            { collapse: 'collapse' as const, source: 'a   b\nc', expected: 'a b c' },
            { collapse: 'collapse' as const, source: '漢\n字', expected: '漢字' },
            { collapse: 'preserve-breaks' as const, source: 'a   b\n  c', expected: 'a b\nc' },
            { collapse: 'discard' as const, source: 'a   b\nc', expected: 'abc' },
            { collapse: 'preserve' as const, source: 'a  \nb', expected: 'a  \nb' },
            { collapse: 'preserve-spaces' as const, source: 'a\nb', expected: 'a b' },
            { collapse: 'break-spaces' as const, source: 'a  b', expected: 'a  b' },
        ] as const)(
            'applies whiteSpace.collapse $collapse on "$source"',
            Effect.fnUntraced(function* ({ collapse, source, expected }) {
                const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
                const paragraph = yield* makeParagraph(source, inter, { paragraph: ParagraphStyle.make({ whiteSpace: { collapse, wrap: 'wrap' } }) });
                assert.strictEqual(paragraph.text, expected);
            }),
        );

        methods.effect(
            'fits each line greedily or minimizes paragraph-wide badness across competing breakpoints',
            Effect.fnUntraced(function* () {
                const face = yield* Face.open(
                    Face.Source.make({
                        data: SyntheticFont.build({
                            family: 'BreakProbe',
                            glyphs: [
                                { name: 'A', unicode: 0x41, advance: 500, right: 400, top: 700 },
                                { name: 'space', unicode: 0x20, advance: 500, right: 0, top: 0 },
                            ],
                        }),
                    }),
                );
                const text = 'AAA AA AA AAAAA';
                const firstFit = yield* makeParagraph(text, face, { paragraph: ParagraphStyle.make({ breaking: { _tag: 'FirstFit' } }) });
                const totalFit = yield* makeParagraph(text, face, { paragraph: ParagraphStyle.make({ breaking: ParagraphStyle.fields.breaking.schema.cases.TotalFit.make({}) }) });
                assert.deepStrictEqual(
                    firstFit.compose(48).map((line) => line.runs.map(({ span }) => span.slice(text)).join('')),
                    ['AAA AA', 'AA', 'AAAAA'],
                );
                assert.deepStrictEqual(
                    totalFit.compose(48).map((line) => line.runs.map(({ span }) => span.slice(text)).join('')),
                    ['AAA', 'AA AA', 'AAAAA'],
                );
            }),
        );

        methods.effect(
            'handles nowrap, tabs with decimal alignment and dot leaders, drop caps, optical margins, hyphenateLimitChars, and ParagraphStyle.merge',
            Effect.fnUntraced(function* () {
                const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));

                const nowrap = yield* makeParagraph('alpha beta gamma delta', inter, { paragraph: ParagraphStyle.make({ whiteSpace: { collapse: 'collapse', wrap: 'nowrap' } }) });
                assert.strictEqual(nowrap.compose(60).length, 1);

                const tabbed = yield* makeParagraph('Item\t12.50\tEnd', inter, {
                    paragraph: ParagraphStyle.make({
                        whiteSpace: { collapse: 'preserve', wrap: 'wrap' },
                        tabs: {
                            size: { _tag: 'Spaces', count: 4 },
                            stops: [
                                { position: 120, alignment: { _tag: 'Character', character: '.' }, leader: Option.some('.') },
                                { position: 220, alignment: { _tag: 'End' }, leader: Option.none() },
                            ],
                        },
                    }),
                });
                const [tabLine] = tabbed.compose(260);
                assert.closeTo(tabLine.advance(), 220, 1e-6);
                const decimal = tabLine
                    .placed()
                    .filter(({ run }) => run.span.contains('Item\t12'.length))
                    .flatMap(({ glyphs }) => glyphs)
                    .find(({ cluster }) => cluster === 'Item\t12'.length);
                assert.isDefined(decimal);
                assert.closeTo(decimal.pen.x + decimal.xOffset, 120, 1e-6);

                const dropCap = yield* makeParagraph(PROSE, inter, {
                    paragraph: ParagraphStyle.make({ initialLetter: Option.some({ size: 3, sink: Option.some(3) }) }),
                });
                const dropLines = dropCap.compose(200);
                assert.isAbove(dropLines.length, 3);
                const [firstDrop, secondDrop] = dropLines;
                assert.isDefined(secondDrop);
                assert.isAbove(secondDrop.offset, firstDrop.offset);

                const optical = yield* makeParagraph('"Typography," said the printer.', inter, {
                    paragraph: ParagraphStyle.make({ margins: { _tag: 'Optical', hanging: 'all-line-edges' } }),
                });
                const [opticalLine] = optical.compose(400);
                assert.isAbove(opticalLine.hang.start, 0);

                const limited = yield* makeParagraph('internationalization', inter, {
                    paragraph: ParagraphStyle.make({
                        hyphens: 'auto',
                        hyphenateLimitChars: { word: Option.some(25), before: Option.none(), after: Option.none() },
                    }),
                });
                assert.isFalse(limited.breaks.breaks.some((point) => point._tag === 'Hyphenation'));

                const merged = yield* ParagraphStyle.merge(ParagraphStyle.make({}), {
                    alignment: { _tag: 'Justified', last: 'center', single: 'end' },
                    hyphens: 'auto',
                });
                assert.strictEqual(merged.lineAlignment({ direction: 'LTR', single: false, last: false }), 'justified');
                assert.strictEqual(merged.lineAlignment({ direction: 'LTR', single: false, last: true }), 'center');
                assert.strictEqual(merged.lineAlignment({ direction: 'LTR', single: true, last: false }), 'end');
            }),
        );

        methods.effect(
            'justifies prose with word/letter/glyph/wdth mechanisms, elongates Arabic with Tatweel and Stretched kashida, and applies French punctuation autospace',
            Effect.fnUntraced(function* () {
                const flex = yield* Face.open(Face.Source.make({ data: GOOGLE_SANS_WOFF2 }));
                const justified = yield* makeParagraph(PROSE, flex, {
                    paragraph: ParagraphStyle.make({
                        alignment: { _tag: 'Justified', last: 'start', single: 'justified' },
                        spacing: {
                            word: { min: 0.75, desired: 1, max: 1.5 },
                            letter: { min: -0.02, desired: 0, max: 0.05 },
                            glyph: { min: 0.9, desired: 1, max: 1.1 },
                        },
                    }),
                });
                const [firstJustified] = justified.compose(200);
                assert.closeTo(firstJustified.advance(), 200, 4);

                const arabicData = SyntheticFont.build({
                    family: 'ArabicProbe',
                    glyphs: [
                        { name: 'space', unicode: 0x20, advance: 250, right: 0, top: 0 },
                        { name: 'alef', unicode: 0x06_27, advance: 400, right: 300, top: 700 },
                        { name: 'beh', unicode: 0x06_28, advance: 600, right: 500, top: 500 },
                        { name: 'teh', unicode: 0x06_2a, advance: 600, right: 500, top: 500 },
                        { name: 'seen', unicode: 0x06_33, advance: 700, right: 600, top: 500 },
                        { name: 'tatweel', unicode: 0x06_40, advance: 200, right: 200, top: 150 },
                        { name: 'lam', unicode: 0x06_44, advance: 500, right: 400, top: 700 },
                        { name: 'meem', unicode: 0x06_45, advance: 600, right: 500, top: 500 },
                    ],
                });
                const arabicFace = yield* Face.open(Face.Source.make({ data: arabicData }));
                const arabicText = 'سلام بسلام';
                const tatweelPara = yield* makeParagraph(arabicText, arabicFace, {
                    paragraph: ParagraphStyle.make({
                        direction: Option.some('RTL'),
                        alignment: { _tag: 'Justified', last: 'justified', single: 'justified' },
                        kashida: ParagraphStyle.fields.kashida.schema.cases.Tatweel.make({ lower: 1, upper: 6 }),
                    }),
                    character: CharacterStyle.make({ size: 20, language: Option.some('ar') }),
                });
                const stretchedPara = yield* makeParagraph(arabicText, arabicFace, {
                    paragraph: ParagraphStyle.make({
                        direction: Option.some('RTL'),
                        alignment: { _tag: 'Justified', last: 'justified', single: 'justified' },
                        kashida: ParagraphStyle.fields.kashida.schema.cases.Stretched.make({ lower: 1, upper: 6 }),
                    }),
                    character: CharacterStyle.make({ size: 20, language: Option.some('ar') }),
                });
                const naturalWidth = tatweelPara.measure(Infinity).width;
                const [tatweelLine] = tatweelPara.compose(naturalWidth + 32);
                const [stretchedLine] = stretchedPara.compose(naturalWidth + 32);
                assert.isAbove(tatweelLine.addedWidths.kashida, 0);
                assert.isAbove(stretchedLine.addedWidths.kashida, 0);

                const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
                const frenchAutospace = { spacing: { _tag: 'Spaced', contexts: ['punctuation'], existing: 'insert' }, size: 0.125 } as const;
                const frPara = yield* makeParagraph('bonjour; monde!', inter, {
                    character: CharacterStyle.make({ size: 20, language: Option.some('fr'), autospace: frenchAutospace }),
                });
                const enPara = yield* makeParagraph('bonjour; monde!', inter, {
                    character: CharacterStyle.make({ size: 20, language: Option.some('en'), autospace: frenchAutospace }),
                });
                assert.isAbove(frPara.compose(400)[0].advance(), enPara.compose(400)[0].advance());
            }),
        );

        methods.effect(
            'threads multi-column LTR/RTL Frames with Keep verdicts, overflow, balance, vertical alignment, baseline grid, and polygon exclusions',
            Effect.fnUntraced(function* () {
                const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
                const p1 = yield* makeParagraph(PROSE, inter, {
                    paragraph: ParagraphStyle.make({ keep: { next: 0, lines: { _tag: 'Ends', start: 2, end: 2 }, start: 'anywhere' } }),
                });
                const p2 = yield* makeParagraph(PROSE, inter, {
                    paragraph: ParagraphStyle.make({ keep: { next: 0, lines: { _tag: 'Together' }, start: 'column' }, grid: 'all' }),
                });

                const [firstFrame, secondFrame] = Frame.of(
                    [p1, p2],
                    [
                        Frame.Setting.make({
                            box: Box.make({ x: 0, y: 0, width: 320, height: 70 }),
                            columns: 2,
                            gap: 20,
                            grid: Option.some({ increment: 20, start: 20 }),
                        }),
                        Frame.Setting.make({
                            box: Box.make({ x: 0, y: 100, width: 320, height: 220 }),
                            columns: 2,
                            gap: 20,
                            balance: true,
                            vertical: { _tag: 'Bottom' },
                            firstBaseline: { _tag: 'Fixed', offset: 24 },
                        }),
                    ],
                );
                assert.isDefined(secondFrame);
                assert.isTrue(Option.isSome(firstFrame.overflow));
                assert.isTrue(Option.isNone(secondFrame.overflow));
                const [started] = secondFrame.columns.flatMap(({ lines }) => lines);
                assert.isDefined(started);
                assert.deepStrictEqual(Option.getOrThrow(firstFrame.overflow), { paragraph: started.paragraph, line: started.index });
                assert.deepStrictEqual(
                    [firstFrame, secondFrame].flatMap(({ columns }) => columns.flatMap(({ lines }) => lines.map(({ paragraph, index }) => ({ paragraph, index })))),
                    [p1, p2].flatMap((paragraph, at) => Array.makeBy(paragraph.compose(150).length, (index) => ({ paragraph: at, index }))),
                );
                assert.strictEqual(firstFrame.columns.length, 2);
                const [firstCol, secondCol] = firstFrame.columns;
                assert.isDefined(secondCol);
                assert.isBelow(firstCol.box.x, secondCol.box.x);

                const obstacle = Region.of(Path.fromShape(Path.Shape.cases.Rect.make({ x: 0, y: 0, width: 90, height: 40 })));
                const [excludedFrame] = Frame.of(
                    [p1],
                    [
                        Frame.Setting.make({
                            box: Box.make({ x: 0, y: 0, width: 220, height: 260 }),
                            columns: 1,
                            gap: 0,
                            exclusions: [obstacle],
                        }),
                    ],
                );
                assert.isAbove(excludedFrame.columns[0].lines.length, p1.compose(220).length);

                const arabicData = SyntheticFont.build({
                    family: 'RtlFrameProbe',
                    glyphs: [
                        { name: 'space', unicode: 0x20, advance: 250, right: 0, top: 0 },
                        { name: 'alef', unicode: 0x06_27, advance: 500, right: 400, top: 700 },
                        { name: 'beh', unicode: 0x06_28, advance: 500, right: 400, top: 500 },
                    ],
                });
                const arabicFace = yield* Face.open(Face.Source.make({ data: arabicData }));
                const rtlPara = yield* makeParagraph('اب اب اب اب اب اب اب اب', arabicFace, {
                    paragraph: ParagraphStyle.make({ direction: Option.some('RTL') }),
                });
                const [rtlFrame] = Frame.of([rtlPara], [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 220, height: 120 }), columns: 2, gap: 20 })]);
                const [rtlCol0, rtlCol1] = rtlFrame.columns;
                assert.isDefined(rtlCol1);
                assert.isAbove(rtlCol0.box.x, rtlCol1.box.x);
            }),
        );

        methods.effect(
            'computes Caret hit/selection, skipInk Decoration splits and emphasis, Ruby inline, TextPath warp, Verse fallback, and MathTable Formula layout',
            Effect.fnUntraced(function* () {
                const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
                const descenderPara = yield* makeParagraph('pgyq', inter, { character: CharacterStyle.make({ size: 24, language: Option.some('en') }) });
                const [descenderLine] = descenderPara.compose(300);

                const caret = Caret.of(descenderPara, descenderLine);
                assert.strictEqual(caret.positions.length, 5);
                const startHit = caret.hit(0);
                assert.strictEqual(startHit.offset, 0);
                assert.strictEqual(startHit.affinity, 'after');
                const endHit = caret.hit(descenderLine.advance());
                assert.strictEqual(endHit.offset, 4);
                assert.strictEqual(endHit.affinity, 'before');
                const selection = caret.selection(Span.make({ start: 1, end: 3 }));
                const [, startSelection, , endSelection] = caret.positions;
                assert.isDefined(startSelection);
                assert.isDefined(endSelection);
                assert.deepStrictEqual(selection, [{ start: startSelection.x, end: endSelection.x }]);

                const skipAuto = Decoration.of(descenderLine, { kind: Decoration.Kind.Underline({ position: 'from-font', offset: 0 }), thickness: Option.none(), skipInk: 'auto' });
                const skipNone = Decoration.of(descenderLine, { kind: Decoration.Kind.Underline({ position: 'from-font', offset: 0 }), thickness: Option.none(), skipInk: 'none' });
                const strike = Decoration.of(descenderLine, { kind: Decoration.Kind.LineThrough({ offset: 0 }), thickness: Option.none(), skipInk: 'none' });
                const overline = Decoration.of(descenderLine, { kind: Decoration.Kind.Overline({ offset: 0 }), thickness: Option.none(), skipInk: 'none' });
                assert.strictEqual(skipNone.length, 1);
                const [unbroken] = skipNone;
                assert.isDefined(unbroken);
                assert.closeTo(unbroken.end - unbroken.start, descenderLine.advance(), 1e-6);
                assert.isAbove(skipAuto.length, skipNone.length);
                assert.isBelow(Number.sumAll(skipAuto.map(({ start, end }) => end - start)), descenderLine.advance());
                assert.strictEqual(strike.length, 1);
                assert.strictEqual(overline.length, 1);
                const marks = Decoration.emphasis(descenderPara, descenderLine, { mark: '•', position: 'over' });
                assert.strictEqual(marks.length, 4);

                const baseA = yield* makeParagraph('Base', inter);
                const noteA = yield* makeParagraph('note', inter, { character: CharacterStyle.make({ size: 8, language: Option.some('en') }) });
                const noteB = yield* makeParagraph('sub', inter, { character: CharacterStyle.make({ size: 8, language: Option.some('en') }) });
                const ruby = Ruby.of(
                    [baseA],
                    [
                        { annotations: [noteA], position: 'alternate' },
                        { annotations: [noteB], position: 'alternate' },
                    ],
                );
                const inlineRuby = ruby.inline(BidiInfo.of('x\u{FFFC}y', Option.some('LTR')), 1);
                assert.isAbove(inlineRuby.width, 0);
                assert.deepStrictEqual(
                    Array.sort(
                        inlineRuby.runs.map(({ y }) => Math.sign(y)),
                        Order.Number,
                    ),
                    [-1, 0, 1],
                );

                const curve = Path.fromShape(Path.Shape.cases.Line.make({ x1: 0, y1: 0, x2: 200, y2: 0 }));
                const onLeft = TextPath.of(descenderLine, curve, { side: 'left' });
                const onRight = TextPath.of(descenderLine, curve, { side: 'right' });
                assert.strictEqual(onLeft.length, 4);
                assert.strictEqual(onRight.length, 4);
                const [firstOnLeft, secondOnLeft] = onLeft;
                assert.isDefined(firstOnLeft);
                assert.isDefined(secondOnLeft);
                assert.closeTo(firstOnLeft.warp(Point.of(0, 0)).x, 0, 1e-6);
                assert.isAbove(secondOnLeft.warp(Point.of(0, 0)).x, 0);
                const [firstOnRight, secondOnRight] = onRight;
                assert.isDefined(firstOnRight);
                assert.isDefined(secondOnRight);
                assert.closeTo(firstOnRight.warp(Point.zero).x, 200, 1e-6);
                assert.closeTo(secondOnRight.warp(Point.zero).x, 200 - secondOnLeft.warp(Point.zero).x, 1e-6);

                const h1 = yield* makeParagraph('First hemistich', inter);
                const h2 = yield* makeParagraph('Second hemistich', inter);
                const verseSettings = [Verse.Setting.cases.Columns.make({ gap: 20 }), Verse.Setting.cases.Staggered.make({ indent: 24 })] as const;
                const wideVerse = Verse.of([h1, h2], 400, verseSettings);
                const narrowVerse = Verse.of([h1, h2], 180, verseSettings);
                assert.deepStrictEqual(wideVerse.hemistichs.map(Struct.get('row')), [0, 0]);
                assert.deepStrictEqual(narrowVerse.hemistichs.map(Struct.get('row')), [0, 1]);

                assert.isTrue(Option.isNone(MathTable.of(inter)));
                const constants = new Uint8Array(214);
                const constView = new DataView(constants.buffer);
                const entries: readonly (readonly [keyof typeof MathConstant, number])[] = [
                    ['SCRIPT_PERCENT_SCALE_DOWN', 70],
                    ['SCRIPT_SCRIPT_PERCENT_SCALE_DOWN', 50],
                    ['AXIS_HEIGHT', 250],
                    ['FRACTION_NUMERATOR_DISPLAY_STYLE_SHIFT_UP', 550],
                    ['FRACTION_DENOMINATOR_DISPLAY_STYLE_SHIFT_DOWN', 500],
                    ['FRACTION_NUM_DISPLAY_STYLE_GAP_MIN', 100],
                    ['FRACTION_DENOM_DISPLAY_STYLE_GAP_MIN', 100],
                    ['FRACTION_RULE_THICKNESS', 40],
                    ['RADICAL_VERTICAL_GAP', 60],
                    ['RADICAL_DISPLAY_STYLE_VERTICAL_GAP', 80],
                    ['RADICAL_RULE_THICKNESS', 50],
                    ['RADICAL_EXTRA_ASCENDER', 50],
                ];
                entries.forEach(([key, value]) => {
                    const index = MathConstant[key];
                    constView.setInt16(index < 4 ? index * 2 : 8 + (index - 4) * 4, value);
                });
                const mathTableBytes = SyntheticFont.concat([SyntheticFont.u16(1), SyntheticFont.u16(0), SyntheticFont.u16(10), SyntheticFont.u16(0), SyntheticFont.u16(0), constants]);
                const mathData = SyntheticFont.build({
                    family: 'MathProbe',
                    glyphs: [
                        { name: 'a', unicode: 0x61, advance: 500, right: 450, top: 500 },
                        { name: 'b', unicode: 0x62, advance: 500, right: 450, top: 700 },
                        { name: 'x', unicode: 0x78, advance: 500, right: 450, top: 500 },
                        { name: 'mathItalicX', unicode: 0x1_d4_65, advance: 520, right: 460, top: 500 },
                        { name: 'mathItalicA', unicode: 0x1_d4_4e, advance: 520, right: 460, top: 500 },
                        { name: 'mathItalicB', unicode: 0x1_d4_4f, advance: 520, right: 460, top: 700 },
                        { name: 'two', unicode: 0x32, advance: 500, right: 450, top: 700 },
                        { name: 'plus', unicode: 0x2b, advance: 600, right: 500, top: 500 },
                        { name: 'radical', unicode: 0x22_1a, advance: 600, right: 550, top: 800 },
                    ],
                    tables: new Map([['MATH', mathTableBytes]]),
                });
                const mathFace = yield* Face.open(Face.Source.make({ data: mathData }));
                const mathTable = Option.getOrThrow(MathTable.of(mathFace));
                assert.closeTo(mathTable.constants.SCRIPT_PERCENT_SCALE_DOWN, 0.7, 1e-6);
                assert.closeTo(mathTable.constants.AXIS_HEIGHT, 0.25, 1e-6);
                assert.closeTo(mathTable.constants.FRACTION_RULE_THICKNESS, 0.04, 1e-6);
                assert.closeTo(mathTable.constants.RADICAL_RULE_THICKNESS, 0.05, 1e-6);

                const formula = yield* Formula.of(
                    Formula.Element.Mfrac({
                        numerator: Formula.Element.Msup({ base: Formula.Element.Mi({ text: 'x' }), sup: Formula.Element.Mn({ text: '2' }) }),
                        denominator: Formula.Element.Msqrt({ base: Formula.Element.Mrow({ children: [Formula.Element.Mi({ text: 'a' }), Formula.Element.Mo({ text: '+', attributes: {} }), Formula.Element.Mi({ text: 'b' })] }) }),
                        thickness: Option.none(),
                    }),
                    mathTable,
                    { style: CharacterStyle.make({ size: 20 }), display: 'block' },
                );
                assert.isAbove(formula.width, 0);
                assert.strictEqual(formula.glyphs.length, 6);
                assert.strictEqual(formula.rules.length, 2);
                const [radicalRule, fractionRule] = formula.rules;
                assert.isDefined(radicalRule);
                assert.isDefined(fractionRule);
                assert.closeTo(radicalRule.height, 1, 1e-6);
                assert.closeTo(fractionRule.height, 0.8, 1e-6);

                const missingFormula = yield* Effect.flip(Formula.of(Formula.Element.Mtext({ text: '\u{10FFFD}' }), mathTable, { style: CharacterStyle.make({ size: 20 }) }));
                assert.isTrue(Schema.is(TypographyError)(missingFormula));
                assert.strictEqual(missingFormula.reason._tag, 'Unmapped');
            }),
        );
    });
});
