import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Frame } from '@rasm/typography/composition/frame';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { Span } from '@rasm/typography/text/span';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Region } from '@rasm/vector/region';
import { Array, Effect, Layer, Option } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTER_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));
const FACE_LAYER = Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto);
const PROSE = 'Typography is the art and technique of arranging type to make written language legible, readable, and appealing when displayed.';

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeParagraph = (text: string, face: Face, options: { readonly paragraph?: ParagraphStyle; readonly character?: CharacterStyle } = {}) =>
    Paragraph.of(text, options.paragraph ?? ParagraphStyle.make({}), [Paragraph.Styled.Text({ span: Span.of(text), style: options.character ?? CharacterStyle.make({ size: 16, language: Option.some('en') }), font: FontStack.of([face]) })]);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Frame layout', (methods) => {
    methods.effect(
        'threads multi-column LTR/RTL Frames with Keep verdicts, overflow, balance, vertical alignment, baseline grid, and polygon exclusions',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const p1 = yield* makeParagraph(PROSE, inter, { paragraph: ParagraphStyle.make({ keep: { next: 0, lines: { _tag: 'Ends', start: 2, end: 2 }, start: 'anywhere' } }) });
            const p2 = yield* makeParagraph(PROSE, inter, { paragraph: ParagraphStyle.make({ keep: { next: 0, lines: { _tag: 'Together' }, start: 'column' }, grid: 'all' }) });

            const [firstFrame, secondFrame] = Frame.of(
                [p1, p2],
                [
                    Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 320, height: 70 }), columns: 2, gap: 20, grid: Option.some({ increment: 20, start: 20 }) }),
                    Frame.Setting.make({ box: Box.make({ x: 0, y: 100, width: 320, height: 220 }), columns: 2, gap: 20, balance: true, vertical: { _tag: 'Bottom' }, firstBaseline: { _tag: 'Fixed', offset: 24 } }),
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
            const [excludedFrame] = Frame.of([p1], [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 220, height: 260 }), columns: 1, gap: 0, exclusions: [obstacle] })]);
            assert.isAbove(excludedFrame.columns[0].lines.length, p1.compose(220).length);

            const arabicData = syntheticFont({
                family: 'RtlFrameProbe',
                glyphs: [
                    { name: 'space', unicode: 0x20, advance: 250, right: 0, top: 0 },
                    { name: 'alef', unicode: 0x06_27, advance: 500, right: 400, top: 700 },
                    { name: 'beh', unicode: 0x06_28, advance: 500, right: 400, top: 500 },
                ],
            });
            const arabicFace = yield* Face.open(Face.Source.make({ data: arabicData }));
            const rtlPara = yield* makeParagraph('اب اب اب اب اب اب اب اب', arabicFace, { paragraph: ParagraphStyle.make({ direction: Option.some('RTL') }) });
            const [rtlFrame] = Frame.of([rtlPara], [Frame.Setting.make({ box: Box.make({ x: 0, y: 0, width: 220, height: 120 }), columns: 2, gap: 20 })]);
            const [rtlCol0, rtlCol1] = rtlFrame.columns;
            assert.isDefined(rtlCol1);
            assert.isAbove(rtlCol0.box.x, rtlCol1.box.x);
        }),
    );
});
