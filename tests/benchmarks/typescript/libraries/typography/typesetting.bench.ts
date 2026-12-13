import { hash } from 'node:crypto';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Line } from '@rasm/typography/composition/line';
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
import { Array, Effect, Layer, MutableRef, Option, Record, Stream, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { assert, describe, it } from 'vitest';
import { TypographyCorpus } from '#/corpus';
import { Wasm } from '#/wasm';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(100, 20_000);
const WIDTH = 280;
const TYPOGRAPHY = ParagraphStyle.fields;
const SHAPING_STYLE = CharacterStyle.make({ size: 12, weight: 540, features: { liga: 1, kern: 1 } });
const BODY_STYLE = CharacterStyle.make({ size: 11, weight: 450 });
const KASHIDA = TYPOGRAPHY.kashida.schema.cases.Tatweel.make({ lower: 1, upper: 3, fractional: true });
const MARGINS = TYPOGRAPHY.margins.schema.cases.Optical.make({ hanging: 'all-line-edges' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const layoutProof = (lines: readonly Line[]) =>
    lines.map((line) => [
        line.advance(),
        line.hang.start,
        line.hang.end,
        Record.toEntries(line.addedWidths),
        line.runs.map(
            Line.Run.match({
                Shaped: ({ shaped, span }) => [span.start, span.end, shaped.glyphs.map(({ glyph, cluster, xAdvance, yAdvance, xOffset, yOffset, scale }) => [glyph, cluster, xAdvance, yAdvance, xOffset, yOffset, scale.x, scale.y])],
                Inline: ({ span, width }) => [span.start, span.end, width],
            }),
        ),
    ]);

const buildDocument = (stack: FontStack, breaking: ParagraphStyle['breaking'], count: number) =>
    Effect.forEach(
        Array.makeBy(count, (index) => index),
        (index) => {
            const text = TypographyCorpus.text(Array.getUnsafe([TypographyCorpus.latin, TypographyCorpus.persian, TypographyCorpus.mixed], index % 3), 480 + (index % 5) * 15).trim();
            const style = ParagraphStyle.make({
                alignment: TYPOGRAPHY.alignment.schema.cases.Justified.make({}),
                breaking,
                margins: MARGINS,
                kashida: KASHIDA,
                priority: { word: 9 },
                spacing: { word: { min: 0.8, desired: 1, max: 1.5 } },
            });
            return Paragraph.of(text, style, [Paragraph.Styled.Text({ span: Span.of(text), style: BODY_STYLE, font: stack })]);
        },
    );

const assertComposed = (lines: readonly Line[], count: number) => {
    assert.isAtLeast(lines.length, count * 6);
    assert.isAtMost(lines.length, count * 12);
    assert.isTrue(lines.every((line) => Number.isFinite(line.advance()) && line.advance() > 0));
    assert.isTrue(lines.every((line) => line.runs.every(Line.Run.match({ Inline: () => true, Shaped: ({ shaped }) => shaped.missing.length === 0 && shaped.glyphs.length > 0 }))));
};

const freshFaces = Face.layer(4).pipe(Layer.provide(Digest.layerWebCrypto), Layer.build, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/typography', () => {
    it('shapes mixed bidi text through font fallback and variation resolution', { timeout: 300_000 }, async ({ bench }) => {
        const fonts = await Effect.runPromise(TypographyCorpus.read.pipe(Effect.flatMap(TypographyCorpus.open)));
        const stack = FontStack.of([fonts.inter], [fonts.naskh]);
        const rows = Array.map(SIZES, (length) => {
            const text = TypographyCorpus.text(TypographyCorpus.mixed, length);
            assert.deepStrictEqual(stack.missing(text, SHAPING_STYLE), []);
            return [
                BenchmarkCase.sync(bench, `shapedText.of mixed bidi ${length} chars`, {
                    work: () => {
                        const bidi = BidiInfo.of(text, Option.none());
                        return stack.runs(text, SHAPING_STYLE).flatMap(({ span, face, synthesis }) => {
                            const instance = Variations.font(face, SHAPING_STYLE, synthesis);
                            return bidi.runs(span).map(({ span: item, direction }) => ShapedText.of(instance, ShapedText.Run.make({ text, item: Option.some(item), direction: Option.some(direction) }), SHAPING_STYLE));
                        });
                    },
                    validate: (shaped) => {
                        assert.isAbove(new Set(shaped.map(({ direction }) => direction)).size, 1);
                        assert.deepStrictEqual(
                            shaped.flatMap(({ missing }) => missing),
                            [],
                        );
                        assert.isTrue(shaped.flatMap(({ glyphs }) => glyphs).every(({ glyph, cluster }) => glyph !== 0 && cluster >= 0 && cluster < text.length));
                    },
                    fingerprint: (shaped) => shaped.flatMap(({ glyphs }) => glyphs),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it.for([TYPOGRAPHY.breaking.schema.cases.FirstFit.make({}), TYPOGRAPHY.breaking.schema.cases.TotalFit.make({})])('builds and composes justified multilingual paragraphs with optical margins and kashida in $_tag', { timeout: 900_000 }, async (breaking, { bench }) => {
        const fonts = await Effect.runPromise(TypographyCorpus.read.pipe(Effect.flatMap(TypographyCorpus.open)));
        const stack = FontStack.of([fonts.serif], [fonts.naskh], [fonts.inter]);
        const rows = await Effect.runPromise(
            Effect.forEach(Array.make(10, 200), (count) =>
                Effect.map(buildDocument(stack, breaking, count), (paragraphs) => [
                    BenchmarkCase.sync(bench, `paragraph.compose ${breaking._tag} ${count} paragraphs`, {
                        work: () => paragraphs.flatMap((paragraph) => paragraph.compose(WIDTH)),
                        validate: (lines) => {
                            assertComposed(lines, count);
                            assert.isTrue(lines.some(({ hang }) => hang.start > 0 || hang.end > 0));
                            assert.isTrue(lines.some(({ addedWidths }) => addedWidths.kashida > 0));
                        },
                        fingerprint: layoutProof,
                    }),
                    BenchmarkCase.async(bench, `paragraph.of+compose ${breaking._tag} ${count} paragraphs`, {
                        work: () => Effect.runPromise(buildDocument(stack, breaking, count).pipe(Effect.map((built) => built.flatMap((paragraph) => paragraph.compose(WIDTH))))),
                        validate: (lines) => assertComposed(lines, count),
                        fingerprint: layoutProof,
                    }),
                ]),
            ),
        );
        await Oracle.scale(bench, rows, { iterations: 8, warmupIterations: 1, warmupTime: 0 });
    });

    it('computes outline-derived optical kerning and multilingual fallback runs', async ({ bench }) => {
        const fonts = await Effect.runPromise(TypographyCorpus.read.pipe(Effect.flatMap(TypographyCorpus.open)));
        const stack = FontStack.of([fonts.serif], [fonts.naskh], [fonts.inter]);
        const styles = [24, 14].map((size) => CharacterStyle.make({ size, kerning: 'optical', language: Option.some('en') }));
        const kerner = OpticalKerning.make({ prior: Option.some({ depth: 0.25, scale: 0.5, residual: 0 }) });
        const rows = Array.map(Array.make(10, 200), (pairs) => {
            const heading = TypographyCorpus.text('AVATAR WAVE TYPOGRAPHY ARCHITECTURAL DRAFTING — OFFICE FLOOR PLAN AND EDITORIAL SPACING ', pairs + 1);
            const mixed = TypographyCorpus.text(TypographyCorpus.mixed, pairs + 1);
            const runs = Array.prepend(
                Array.makeBy(Math.ceil(pairs / 4), (index) => ({
                    span: Span.make({ start: 1 + index * 4, end: Math.min(heading.length, 5 + index * 4) }),
                    face: fonts.serif,
                    synthesis: Face.Synthesis.make({}),
                    style: Array.getUnsafe(styles, (index + 1) % styles.length),
                })),
                { span: Span.make({ start: 0, end: 1 }), face: fonts.serif, synthesis: Face.Synthesis.make({}), style: Array.getUnsafe(styles, 0) },
            );
            const bidi = BidiInfo.of(heading, Option.some('LTR'));
            assert.deepStrictEqual(stack.missing(mixed, BODY_STYLE), []);
            return [
                BenchmarkCase.async(bench, `opticalKerning.kerns ${pairs} glyph pairs`, {
                    work: () =>
                        Effect.runPromise(
                            kerner.kerns(bidi, runs, Option.none()).pipe(
                                Stream.runCollect,
                                Effect.map((resolved) => resolved.flatMap((kerned) => kerned.rows.map(({ index, length, kerning, stated, baselineShift }) => [index, length, kerning, stated, baselineShift]))),
                            ),
                        ),
                    validate: (kerned) => assert.isNotEmpty(kerned),
                }),
                BenchmarkCase.sync(bench, `fontStack.runs ${pairs} glyph pairs`, {
                    work: () => stack.runs(mixed, BODY_STYLE),
                    validate: (resolved) => {
                        assert.isAbove(new Set(resolved.map(({ face }) => face)).size, 1);
                        assert.strictEqual(Math.sumPrecise(resolved.map(({ span }) => span.length)), mixed.length);
                    },
                    fingerprint: (resolved) => resolved.map(({ face, span }) => [face.glyphCount, span.start, span.end]),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it('loads WOFF2 faces and pins variable subsets encoded as WOFF2', ({ bench }) =>
        Effect.gen(function* () {
            const data = yield* TypographyCorpus.read;
            const fonts = yield* TypographyCorpus.open(data);
            const subsetter = yield* Subset.make;
            const runSync = Effect.runSyncWith(Subset.context(subsetter));
            const style = CharacterStyle.make({ size: 12, weight: 600 });
            const faces = MutableRef.make(yield* freshFaces);
            const run = Effect.runPromiseWith(yield* Effect.context());
            const plans = [
                { face: fonts.inter, data: data.inter, text: TypographyCorpus.latin },
                { face: fonts.serif, data: data.serif, text: TypographyCorpus.latin },
                { face: fonts.naskh, data: data.naskh, text: TypographyCorpus.persian },
                { face: fonts.nastaliq, data: data.nastaliq, text: TypographyCorpus.persian },
            ].map(({ face, data: bytes, text }) => ({
                face,
                text,
                source: Face.Source.make({ data: bytes }),
                plan: Subset.Plan.make({ unicodes: { _tag: 'Text', text }, axes: { wght: { _tag: 'Pinned', value: 600 } }, container: 'woff2', glyphIds: 'retain' }),
            }));
            yield* Effect.forEach(
                plans,
                Effect.fnUntraced(function* ({ face, text, plan }) {
                    const pinned = yield* Face.open(Face.Source.make({ data: runSync(Subset.file(face, plan)) }));
                    const original = ShapedText.of(Variations.font(face, style, Face.Synthesis.make({})), ShapedText.Run.make({ text }), style);
                    const subset = ShapedText.of(pinned, ShapedText.Run.make({ text }), style);
                    assert.isBelow(pinned.sfnt.data.byteLength, face.sfnt.data.byteLength);
                    assert.deepStrictEqual(pinned.axes, []);
                    assert.deepStrictEqual(
                        subset.glyphs.map(({ glyph, cluster }) => [glyph, cluster]),
                        original.glyphs.map(({ glyph, cluster }) => [glyph, cluster]),
                    );
                    assert.isTrue(Array.zip(original.glyphs, subset.glyphs).every(([before, after]) => Math.abs(before.xAdvance - after.xAdvance) <= style.size / face.unitsPerEm && Math.abs(before.yAdvance - after.yAdvance) <= style.size / face.unitsPerEm));
                }),
                { discard: true },
            ).pipe(Effect.provideContext(MutableRef.get(faces)));
            const { memory } = subsetter.wasm;
            const capacity = yield* Wasm.stable(memory, () => {
                runSync(Effect.forEach(plans, ({ face, plan }) => Subset.file(face, plan), { discard: true }));
            });
            const rows = Array.map(Array.make(1, 4), (count) => {
                const held = Array.take(plans, count);
                return [
                    BenchmarkCase.async(bench, `face.open woff2 ${count} faces`, {
                        work: () => Effect.runPromiseWith(MutableRef.get(faces))(Effect.forEach(held, ({ source }) => Face.open(source))),
                        validate: (opened) =>
                            assert.deepStrictEqual(
                                opened.map(({ glyphCount }) => glyphCount),
                                held.map(({ face }) => face.glyphCount),
                            ),
                        fingerprint: (opened) => opened.map(({ glyphCount, unitsPerEm, axes }) => [glyphCount, unitsPerEm, axes.length]),
                        options: {
                            beforeEach: () =>
                                run(
                                    freshFaces.pipe(
                                        Effect.map((next) => MutableRef.set(faces, next)),
                                        Effect.asVoid,
                                    ),
                                ),
                        },
                    }),
                    BenchmarkCase.sync(bench, `subset.file pinned woff2 ${count} faces`, {
                        work: () => runSync(Effect.forEach(held, ({ face, plan }) => Subset.file(face, plan))),
                        validate: (encoded) => {
                            const decoder = new TextDecoder();
                            assert.deepStrictEqual(
                                encoded.map((bytes) => decoder.decode(bytes.subarray(0, 4))),
                                held.map(() => 'wOF2'),
                            );
                        },
                        fingerprint: (encoded) => encoded.map((bytes) => hash('sha256', bytes)),
                    }),
                ];
            });
            yield* Effect.promise(() => Oracle.scale(bench, rows));
            assert.strictEqual(memory.buffer.byteLength, capacity);
        }).pipe(Effect.scoped, Effect.runPromise));

    it('builds outlines for display text with the variable serif face', async ({ bench }) => {
        const fonts = await Effect.runPromise(TypographyCorpus.read.pipe(Effect.flatMap(TypographyCorpus.open)));
        const rows = Array.map(Array.make('AVATAR WAVE', 'AVATAR WAVE TYPOGRAPHY ARCHITECTURAL DRAFTING OFFICE FLOOR PLAN'), (text) => {
            const shaped = ShapedText.of(fonts.serif, ShapedText.Run.make({ text }), SHAPING_STYLE);
            const placed = shaped.placed(Point.zero);
            return [
                BenchmarkCase.sync(bench, `outline.text ${text.length} chars`, {
                    work: () => Outline.text(placed, SHAPING_STYLE.size, fonts.serif),
                    validate: (path) => {
                        assert.isTrue(Option.isSome(path.bounds()));
                        assert.isAbove(path.contours.length, shaped.glyphs.length);
                    },
                    fingerprint: Struct.get('contours'),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });
});
