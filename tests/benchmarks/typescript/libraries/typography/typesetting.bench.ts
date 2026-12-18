import { readFileSync } from 'node:fs';
import { Workload } from '@rasm/bench/workload';
import type { Line } from '@rasm/typography/composition/line';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { Subset } from '@rasm/typography/font/subset';
import { Variations } from '@rasm/typography/font/variations';
import { OpticalKerning } from '@rasm/typography/kerning/optical';
import { Outline } from '@rasm/typography/shaping/outline';
import { ShapedText } from '@rasm/typography/shaping/shaped-text';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { BidiInfo } from '@rasm/typography/text/bidi';
import { Span } from '@rasm/typography/text/span';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Effect, identity, Layer, Option, Order, Record, Stream, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { assert, describe, it } from 'vitest';
import { passage } from '#/passage';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FONTS = Record.map(
    {
        inter: import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2'),
        serif: import.meta.resolve('@fontsource-variable/source-serif-4/files/source-serif-4-latin-wght-normal.woff2'),
        naskh: import.meta.resolve('@fontsource-variable/noto-naskh-arabic/files/noto-naskh-arabic-arabic-wght-normal.woff2'),
        nastaliq: import.meta.resolve('@fontsource-variable/noto-nastaliq-urdu/files/noto-nastaliq-urdu-arabic-wght-normal.woff2'),
    },
    (file) => readFileSync(new URL(file)),
);
const FACES = Layer.provideMerge(Face.layer(Record.size(FONTS)), Digest.layerWebCrypto);
const MEASURE = 280;
const STYLE = CharacterStyle.make({ size: 12, weight: 540, features: { liga: 1, kern: 1 } });
const ARABIC_LETTER = /[\p{Script=Arabic}&&\p{L}]/v;
const LATIN_LETTER = /\p{Script=Latin}/v;
const WHITE_SPACE = /\p{White_Space}/gv;
const WORD = /(?<initial>\P{White_Space})(?<rest>\P{White_Space}*\p{White_Space}*)/gv;

// --- [OPERATIONS] ----------------------------------------------------------------------

const opened = Effect.all(Record.map(FONTS, (data) => Face.open(Face.Source.make({ data })))).pipe(Effect.provide(FACES));

const layout = (paragraphs: readonly (readonly Line[])[]) => paragraphs.map((lines) => lines.map((line) => [line.advance(), line.hang.start, line.hang.end, line.runs.length]));

const assertComposed = (paragraphs: readonly (readonly Line[])[], texts: readonly string[]) => {
    assert.deepStrictEqual(
        Array.zipWith(paragraphs, texts, (lines, text) => lines.flatMap(({ runs }) => runs.map(({ span }) => span.slice(text).replaceAll(WHITE_SPACE, ''))).join('')),
        texts.map((text) => text.replaceAll(WHITE_SPACE, '')),
    );
    assert.isTrue(paragraphs.flat().every((line) => line.overfull || line.advance() - line.hang.start - line.hang.end <= MEASURE * 1.02));
    assert.isTrue(paragraphs.flat().some(({ hang }) => hang.start > 0 || hang.end > 0));
    assert.isTrue(paragraphs.flat().some(({ addedWidths }) => addedWidths.kashida > 0));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/typography', () => {
    it('bidirectional shaping over fallback faces', { timeout: 300_000 }, async ({ bench }) => {
        const { inter, naskh } = await Effect.runPromise(opened);
        const stack = FontStack.of([inter], [naskh]);
        await Workload.measure(
            bench,
            [100, 20_000].map((length) => [length, passage('mixed', length)] as const),
            (workload) => [
                workload('fontStack.runs+ShapedText.of chars', {
                    work: (text) => {
                        const bidi = BidiInfo.of(text, Option.none());
                        return stack.runs(text, STYLE).flatMap(({ span, face, synthesis }) => {
                            const font = Variations.font(face, STYLE, synthesis);
                            return bidi.runs(span).map(({ span: item, direction }) => ({ face, item, shaped: ShapedText.of(font, ShapedText.Run.make({ text, item: Option.some(item), direction: Option.some(direction) }), STYLE) }));
                        });
                    },
                    verify: (runs, text) => {
                        assert.strictEqual(Math.sumPrecise(runs.map(({ item }) => item.length)), text.length);
                        assert.deepStrictEqual(new Set(runs.map(Struct.get('face'))), new Set([inter, naskh]));
                        assert.isTrue(
                            runs.every(({ face, item, shaped: { direction, glyphs } }) => {
                                const letters = item.slice(text);
                                return glyphs.every(({ glyph }) => glyph !== 0) && (!ARABIC_LETTER.test(letters) || (face === naskh && direction === 'RTL')) && (!LATIN_LETTER.test(letters) || (face === inter && direction === 'LTR'));
                            }),
                        );
                    },
                    digest: (runs) => runs.flatMap(({ shaped: { glyphs } }) => glyphs),
                    cost: identity,
                }),
            ],
        );
    });

    it('justified multilingual paragraphs with optical margins and kashida', { timeout: 900_000 }, async ({ bench }) => {
        const { serif, naskh, inter } = await Effect.runPromise(opened);
        const stack = FontStack.of([serif], [naskh], [inter]);
        const { alignment, breaking, kashida, margins } = ParagraphStyle.fields;
        const styles = Record.map({ firstFit: breaking.schema.cases.FirstFit.make({}), totalFit: breaking.schema.cases.TotalFit.make({}) }, (fit) =>
            ParagraphStyle.make({
                alignment: alignment.schema.cases.Justified.make({}),
                breaking: fit,
                margins: margins.schema.cases.Optical.make({ hanging: 'all-line-edges' }),
                kashida: kashida.schema.cases.Tatweel.make({ lower: 1, upper: 3, fractional: true }),
                priority: { word: 9 },
                spacing: { word: { min: 0.8, desired: 1, max: 1.5 } },
            }),
        );
        const built = (texts: readonly string[], style: ParagraphStyle) => Effect.forEach(texts, (text) => Paragraph.of(text, style, [Paragraph.Styled.Text({ span: Span.of(text), style: CharacterStyle.make({ size: 11, weight: 450 }), font: stack })]));
        const inputs = await Effect.runPromise(
            Effect.forEach([10, 200], (count) => {
                const texts = Array.makeBy(count, (index) => passage(Array.getUnsafe(['latin', 'persian', 'mixed'] as const, index % 3), 480 + (index % 5) * 15).trim());
                return Effect.map(Effect.all(Record.map(styles, (style) => built(texts, style))), (paragraphs) => [count, { texts, ...paragraphs }] as const);
            }),
        );
        await Workload.measure(
            bench,
            inputs,
            (workload) => [
                workload('Paragraph.of paragraphs', {
                    work: ({ texts }) => Effect.runPromise(built(texts, styles.firstFit)),
                    verify: (paragraphs, { texts }) =>
                        assertComposed(
                            paragraphs.map((paragraph) => paragraph.compose(MEASURE)),
                            texts,
                        ),
                    digest: (paragraphs) => layout(paragraphs.map((paragraph) => paragraph.compose(MEASURE))),
                    cost: identity,
                }),
                workload('paragraph.compose first-fit paragraphs', { work: ({ firstFit }) => firstFit.map((paragraph) => paragraph.compose(MEASURE)), verify: (paragraphs, { texts }) => assertComposed(paragraphs, texts), digest: layout, cost: identity }),
                workload('paragraph.compose total-fit paragraphs', { work: ({ totalFit }) => totalFit.map((paragraph) => paragraph.compose(MEASURE)), verify: (paragraphs, { texts }) => assertComposed(paragraphs, texts), digest: layout, cost: identity }),
            ],
            { iterations: 8, warmupIterations: 1, warmupTime: 0 },
        );
    });

    it('optical kerning and outlines of display text', async ({ bench }) => {
        const { serif } = await Effect.runPromise(opened);
        const kerner = OpticalKerning.make({ prior: Option.some({ depth: 0.25, scale: 0.5, residual: 0 }) });
        const style = CharacterStyle.make({ size: 24, kerning: 'optical', language: Option.some('en') });
        const smallCapitals = CharacterStyle.make({ ...style, size: 18 });
        await Workload.measure(
            bench,
            [20, 200].map((length) => {
                const text = passage('heading', length);
                const shaped = ShapedText.of(serif, ShapedText.Run.make({ text }), style);
                return [
                    length,
                    {
                        text,
                        bidi: BidiInfo.of(text, Option.some('LTR')),
                        runs: Array.fromIterable(text.matchAll(WORD)).flatMap(({ index, groups: { rest = '' } = {} }) =>
                            [{ span: Span.make({ start: index, end: index + 1 }), style }, ...(rest.length > 0 ? [{ span: Span.make({ start: index + 1, end: index + 1 + rest.length }), style: smallCapitals }] : [])].map((run) => ({ ...run, face: serif, synthesis: Face.Synthesis.make({}) })),
                        ),
                        placed: shaped.placed(Point.zero),
                        advance: Math.sumPrecise(shaped.glyphs.map(Struct.get('xAdvance'))),
                    },
                ] as const;
            }),
            (workload) => [
                workload('opticalKerning.kerns chars', {
                    work: ({ bidi, runs }) =>
                        Effect.runPromise(
                            Array.match(runs, { onEmpty: () => Stream.empty, onNonEmpty: (held) => kerner.kerns(bidi, held, Option.none()) }).pipe(
                                Stream.runCollect,
                                Effect.map((kerned) => kerned.flatMap(Struct.get('rows'))),
                            ),
                        ),
                    verify: (rows, { text, runs }) => {
                        const indices = rows.map(Struct.get('index'));
                        const pairs = rows.filter(({ index }) => text.startsWith('AV', index - 1));
                        assert.includeMembers(
                            runs.filter(({ style: { size } }) => size === smallCapitals.size).map(({ span }) => span.start),
                            indices,
                        );
                        assert.deepStrictEqual(indices, Array.dedupe(indices).toSorted(Order.Number));
                        assert.isNotEmpty(pairs);
                        assert.isTrue(pairs.every(({ kerning }) => kerning < 0));
                    },
                    cost: identity,
                }),
                workload('Outline.text chars', {
                    work: ({ placed }) => Outline.text(placed, style.size, serif),
                    verify: (path, { text, advance }) => {
                        assert.closeTo(Option.getOrThrow(path.bounds()).width, advance, style.size);
                        assert.isAtLeast(path.contours.length, text.replaceAll(WHITE_SPACE, '').length);
                    },
                    digest: Struct.get('contours'),
                    cost: identity,
                }),
            ],
        );
    });

    it('WOFF2 faces opened from their bytes', async ({ bench }) => {
        await Workload.measure(
            bench,
            [[FONTS.inter], Record.values(FONTS)].map((files) => [Math.sumPrecise(files.map(Struct.get('byteLength'))), files] as const),
            (workload) => [
                workload('Face.open bytes', {
                    work: (files) => Effect.runPromise(Effect.forEach(files, (data) => Face.open(Face.Source.make({ data }))).pipe(Effect.provide(FACES))),
                    verify: (faces, files) =>
                        assert.deepStrictEqual(
                            faces.map(({ sfnt: { data } }) => new DataView(data.buffer, data.byteOffset).getUint16(4)),
                            files.map((file) => file.readUInt16BE(12)),
                        ),
                    digest: (faces) => faces.map(({ glyphCount, unitsPerEm, axes }) => [glyphCount, unitsPerEm, axes.length]),
                    cost: identity,
                }),
            ],
        );
    });

    it('static WOFF2 subsets of a variable face', ({ bench }) =>
        Effect.gen(function* () {
            const { inter } = yield* opened;
            const run = Effect.runSyncWith(Subset.context(yield* Subset.make));
            yield* Effect.promise(() =>
                Workload.measure(
                    bench,
                    [1, 9].map((count) => [count, Array.makeBy(count, (index) => Subset.Plan.make({ unicodes: { _tag: 'Text', text: passage('latin', 300) }, axes: { wght: { _tag: 'Pinned', value: 100 * (index + 1) } }, container: 'woff2', glyphIds: 'retain' }))] as const),
                    (workload) => [
                        workload('Subset.file weights', {
                            work: (plans) => run(Effect.forEach(plans, (plan) => Subset.file(inter, plan))),
                            verify: (files, plans) => {
                                assert.strictEqual(files.length, plans.length);
                                assert.isTrue(
                                    files.every((file) => {
                                        const header = new DataView(file.buffer, file.byteOffset);
                                        return header.getUint32(0) === 0x77_4f_46_32 && header.getUint32(8) === file.length && file.length < FONTS.inter.length;
                                    }),
                                );
                            },
                            cost: identity,
                        }),
                    ],
                ),
            );
        }).pipe(Effect.scoped, Effect.runPromise));
});
