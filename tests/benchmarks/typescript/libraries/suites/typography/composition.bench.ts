import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Line } from '@rasm/typography/composition/line';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { OpticalKerning } from '@rasm/typography/kerning/optical';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { BidiInfo } from '@rasm/typography/text/bidi';
import { Span } from '@rasm/typography/text/span';
import { Array, Effect, Option, Record, Stream } from 'effect';
import { assert, describe, it } from 'vitest';
import { TypographyCorpus } from '#/suites/typography/corpus';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WIDTH = 280;
const PARAGRAPH_COUNTS = Array.make(6, 60);
const TYPOGRAPHY = ParagraphStyle.fields;
const CHARACTER = CharacterStyle.make({ size: 11, weight: 450 });
const FIT = [TYPOGRAPHY.breaking.schema.cases.FirstFit.make({}), TYPOGRAPHY.breaking.schema.cases.TotalFit.make({})];
const DOCUMENT_PROFILE = { iterations: 8, warmupIterations: 1, warmupTime: 0 };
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
            const unit = Array.getUnsafe([TypographyCorpus.latin, TypographyCorpus.persian, TypographyCorpus.mixed], index % 3);
            const text = TypographyCorpus.text(unit, 480 + (index % 5) * 15).trim();
            const style = ParagraphStyle.make({
                alignment: TYPOGRAPHY.alignment.schema.cases.Justified.make({}),
                breaking,
                margins: MARGINS,
                kashida: KASHIDA,
                priority: { word: 9 },
                spacing: { word: { min: 0.8, desired: 1, max: 1.5 } },
            });
            return Paragraph.of(text, style, [Paragraph.Styled.Text({ span: Span.of(text), style: CHARACTER, font: stack })]);
        },
    );

const assertComposed = (lines: readonly Line[], count: number) => {
    assert.isAtLeast(lines.length, count * 6);
    assert.isAtMost(lines.length, count * 12);
    assert.isTrue(lines.every((line) => Number.isFinite(line.advance()) && line.advance() > 0));
    assert.isTrue(lines.every((line) => line.runs.every(Line.Run.match({ Inline: () => true, Shaped: ({ shaped }) => shaped.missing.length === 0 && shaped.glyphs.length > 0 }))));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Paragraph composition across justified multilingual editorial documents', () => {
    it.for(FIT)('lays out roughly 50 versus 500 lines with optical margins and kashida in $_tag', { timeout: 900_000 }, async (breaking, { bench }) => {
        const fonts = await Effect.runPromise(TypographyCorpus.read().pipe(Effect.flatMap(TypographyCorpus.open)));
        const stack = FontStack.of([fonts.serif], [fonts.naskh], [fonts.inter]);
        const rows = await Effect.runPromise(
            Effect.forEach(PARAGRAPH_COUNTS, (count) =>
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
                ]),
            ),
        );
        await Oracle.scale(bench, rows, DOCUMENT_PROFILE);
    });

    it('builds shaped paragraph models and composes full documents without reloading font faces', { timeout: 900_000 }, async ({ bench }) => {
        const fonts = await Effect.runPromise(TypographyCorpus.read().pipe(Effect.flatMap(TypographyCorpus.open)));
        const stack = FontStack.of([fonts.serif], [fonts.naskh], [fonts.inter]);
        const breaking = TYPOGRAPHY.breaking.schema.cases.TotalFit.make({});
        const rows = Array.map(PARAGRAPH_COUNTS, (count) => [
            BenchmarkCase.async(bench, `paragraph build+compose TotalFit ${count} paragraphs`, {
                work: () => Effect.runPromise(buildDocument(stack, breaking, count).pipe(Effect.map((paragraphs) => paragraphs.flatMap((paragraph) => paragraph.compose(WIDTH))))),
                validate: (lines) => assertComposed(lines, count),
                fingerprint: layoutProof,
            }),
        ]);
        await Oracle.scale(bench, rows, DOCUMENT_PROFILE);
    });

    it('resolves multilingual fallback runs and computes outline-derived optical kerning for display typography', async ({ bench }) => {
        const fonts = await Effect.runPromise(TypographyCorpus.read().pipe(Effect.flatMap(TypographyCorpus.open)));
        const stack = FontStack.of([fonts.serif], [fonts.naskh], [fonts.inter]);
        const styles = [24, 14].map((size) => CharacterStyle.make({ size, kerning: 'optical', language: Option.some('en') }));
        const kerner = OpticalKerning.make({ prior: Option.some({ depth: 0.25, scale: 0.5, residual: 0 }) });
        const kerningCases = Array.map(Array.make('AVATAR WAVE TYPOGRAPHY', 'AVATAR WAVE TYPOGRAPHY ARCHITECTURAL DRAFTING — OFFICE FLOOR PLAN AND EDITORIAL SPACING'), (text) => {
            const sizes = Array.makeBy(Math.ceil((text.length - 1) / 4), (index) => ({
                span: Span.make({ start: 1 + index * 4, end: Math.min(text.length, 5 + index * 4) }),
                face: fonts.serif,
                synthesis: Face.Synthesis.make({}),
                style: Array.getUnsafe(styles, (index + 1) % styles.length),
            }));
            const runs = Array.prepend(sizes, { span: Span.make({ start: 0, end: 1 }), face: fonts.serif, synthesis: Face.Synthesis.make({}), style: Array.getUnsafe(styles, 0) });
            const bidi = BidiInfo.of(text, Option.some('LTR'));
            return [
                BenchmarkCase.async(bench, `optical kerning mixed point-size heading ${text.length} chars`, {
                    work: async () => {
                        const resolved = await Effect.runPromise(kerner.kerns(bidi, runs, Option.none()).pipe(Stream.runCollect));
                        return resolved.flatMap(({ rows }) => rows.map(({ index, length, kerning, stated, baselineShift }) => [index, length, kerning, stated, baselineShift]));
                    },
                    validate: (rows) => assert.isNotEmpty(rows),
                }),
            ];
        });
        const fallbackCases = Array.map(Array.make(100, 2000, 20_000), (length) => {
            const text = TypographyCorpus.text(TypographyCorpus.mixed, length);
            assert.deepStrictEqual(stack.missing(text, CHARACTER), []);
            return [
                BenchmarkCase.sync(bench, `font fallback mixed script ${length} chars`, {
                    work: () => stack.runs(text, CHARACTER),
                    validate: (runs) => {
                        assert.isAbove(new Set(runs.map(({ face }) => face)).size, 1);
                        assert.strictEqual(Math.sumPrecise(runs.map(({ span }) => span.length)), text.length);
                    },
                    fingerprint: (runs) => runs.map(({ face, span }) => [face.glyphCount, span.start, span.end]),
                }),
            ];
        });
        await Oracle.scale(bench, fallbackCases);
        await Oracle.scale(bench, kerningCases);
    });
});
