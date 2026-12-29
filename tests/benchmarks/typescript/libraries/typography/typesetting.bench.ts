import { readFileSync } from 'node:fs';
import { Workload } from '@rasm/bench/workload';
import type { Line } from '@rasm/typesetting/composition/line';
import { FontLoader } from '@rasm/typesetting/font/loader';
import { FontStack } from '@rasm/typesetting/font/stack';
import { Paragraph } from '@rasm/typesetting/paragraph';
import { BidiLevels } from '@rasm/typesetting/text/bidi-levels';
import { Array, Effect, ManagedRuntime, Order, Record, Struct } from 'effect';
import { assert, describe, it } from 'vitest';
import { passage } from '#/passage';

// --- [VALUES] --------------------------------------------------------------------------

const MEASURE = 280;
const BREAKING = { firstFit: { _tag: 'FirstFit' }, totalFit: { _tag: 'TotalFit' } } as const;
const ARABIC_LETTER = /[\p{Script=Arabic}&&\p{L}]/v;
const LATIN_LETTER = /\p{Script=Latin}/v;
const WHITE_SPACE = /\p{White_Space}/gv;
const WORD = /(?<initial>\P{White_Space})(?<rest>\P{White_Space}*\p{White_Space}*)/gv;

// --- [OPERATIONS] ----------------------------------------------------------------------

const layout = (paragraphs: readonly (readonly Line[])[]) => paragraphs.map((lines) => lines.map((line) => [line.advance(), line.hang.start, line.hang.end, line.runs.length]));

const assertComposed = (paragraphs: readonly (readonly Line[])[], texts: readonly string[]) => {
    assert.deepStrictEqual(
        Array.zipWith(paragraphs, texts, (lines, text) => lines.flatMap(({ runs }) => runs.map(({ span }) => span.slice(text).replaceAll(WHITE_SPACE, ''))).join('')),
        texts.map((text) => text.replaceAll(WHITE_SPACE, '')),
    );
    const lines = paragraphs.flat();
    assert.isTrue(lines.every((line) => line.overfull || line.advance() - line.hang.start - line.hang.end <= MEASURE * 1.02));
    assert.isTrue(lines.some(({ hang }) => hang.start > 0 || hang.end > 0));
    assert.isTrue(lines.some(({ addedWidths }) => addedWidths.kashida > 0));
};

// --- [FIXTURES] ------------------------------------------------------------------------

const FONTS = Record.map(
    {
        inter: import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2'),
        serif: import.meta.resolve('@fontsource-variable/source-serif-4/files/source-serif-4-latin-wght-normal.woff2'),
        naskh: import.meta.resolve('@fontsource-variable/noto-naskh-arabic/files/noto-naskh-arabic-arabic-wght-normal.woff2'),
        nastaliq: import.meta.resolve('@fontsource-variable/noto-nastaliq-urdu/files/noto-nastaliq-urdu-arabic-wght-normal.woff2'),
    },
    (file) => readFileSync(new URL(file)),
);

const FACES = Record.map(FONTS, (data) => FontLoader.use(({ open }) => open(data)));

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/typesetting', () => {
    it('bidirectional shaping over fallback faces', { timeout: 300_000 }, async ({ bench }) => {
        const { inter, naskh } = await Effect.all(Struct.pick(FACES, ['inter', 'naskh'])).pipe(Effect.provide(FontLoader.layer), Effect.runPromise);
        const stack = new FontStack({ families: [[inter], [naskh]] });
        await Workload.measure(
            bench,
            [200, 2000].map((length) => [length, passage('mixed', length)] as const),
            (workload) => [
                workload('FontStack.runs+FontInstance.shape chars', {
                    work: (text) => {
                        const bidi = BidiLevels.of(text);
                        return stack.runs(text, { size: 12, weight: 540, features: { liga: 1, kern: 1 } }).flatMap(({ span, font }) => bidi.runs(span).map((run) => font.shape(text, Struct.pick(run, ['span', 'direction']))));
                    },
                    verify: (runs, text) => {
                        assert.strictEqual(Math.sumPrecise(runs.map(({ span }) => span.length)), text.length);
                        assert.deepStrictEqual(new Set(runs.map(({ font: { face } }) => face)), new Set([inter, naskh]));
                        assert.isTrue(
                            runs.every(({ font: { face }, span, direction, glyphs }) => {
                                const letters = span.slice(text);
                                return glyphs.every(({ glyph }) => glyph !== 0) && (!ARABIC_LETTER.test(letters) || (face === naskh && direction === 'RTL')) && (!LATIN_LETTER.test(letters) || (face === inter && direction === 'LTR'));
                            }),
                        );
                    },
                    digest: (runs) => runs.flatMap(Struct.get('glyphs')),
                }),
            ],
        );
    });

    it('justified multilingual paragraphs with optical margins and kashida', { timeout: 900_000 }, async ({ bench }) => {
        const { serif, naskh, inter } = await Effect.all(Struct.pick(FACES, ['serif', 'naskh', 'inter'])).pipe(Effect.provide(FontLoader.layer), Effect.runPromise);
        const buildParagraphs = (texts: readonly string[], breaking: (typeof BREAKING)[keyof typeof BREAKING]) =>
            Effect.forEach(texts, (text) =>
                Paragraph.of(text, {
                    families: [[serif], [naskh], [inter]],
                    character: { size: 11, weight: 450 },
                    paragraph: { alignment: { _tag: 'Justified' }, breaking, marginAlignment: { _tag: 'Optical', hangingPunctuation: 'all-line-edges' }, kashida: { _tag: 'Tatweel', lower: 1, upper: 3, fractional: true }, priority: { word: 9 }, spacing: { word: { min: 0.8, desired: 1, max: 1.5 } } },
                }),
            );
        const inputs = await Effect.runPromise(
            Effect.forEach([1, 10], (count) => {
                const texts = Array.makeBy(count, (index) => passage(Array.getUnsafe(['mixed', 'latin', 'persian'] as const, index % 3), 480 + (index % 5) * 15).trim());
                return Effect.map(Effect.all(Record.map(BREAKING, (breaking) => buildParagraphs(texts, breaking))), (paragraphs) => [count, { texts, ...paragraphs }] as const);
            }),
        );
        await Workload.measure(bench, inputs, (workload) => [
            workload('Paragraph.of paragraphs', {
                work: ({ texts }) => Effect.runPromise(buildParagraphs(texts, BREAKING.firstFit)),
                verify: (paragraphs, { texts }) =>
                    assertComposed(
                        paragraphs.map((paragraph) => paragraph.compose(MEASURE)),
                        texts,
                    ),
                digest: (paragraphs) => layout(paragraphs.map((paragraph) => paragraph.compose(MEASURE))),
            }),
            workload('paragraph.compose first-fit paragraphs', { work: ({ firstFit }) => firstFit.map((paragraph) => paragraph.compose(MEASURE)), verify: (paragraphs, { texts }) => assertComposed(paragraphs, texts), digest: layout }),
            workload('paragraph.compose total-fit paragraphs', { work: ({ totalFit }) => totalFit.map((paragraph) => paragraph.compose(MEASURE)), verify: (paragraphs, { texts }) => assertComposed(paragraphs, texts), digest: layout }),
        ]);
    });

    it('optical kerning of display text', async ({ bench }) => {
        const serif = await FACES.serif.pipe(Effect.provide(FontLoader.layer), Effect.runPromise);
        await Workload.measure(
            bench,
            [20, 200].map((length) => {
                const text = passage('heading', length);
                return [length, { text, pieces: Array.fromIterable(text.matchAll(WORD)).flatMap(({ groups: { initial = '', rest = '' } = {} }) => [initial, { _tag: 'Text' as const, text: rest, character: { size: 18 } }]) }] as const;
            }),
            (workload) => [
                workload('Paragraph.of optical kerning chars', {
                    work: ({ pieces }) =>
                        Effect.runPromise(Effect.map(Paragraph.of(['', ...pieces], { families: [[serif]], character: { size: 24, language: 'en', kerning: { _tag: 'Optical', prior: { depth: 0.25, scale: 0.5, residual: 0 } } }, paragraph: { direction: 'LTR' } }), ({ kerning }) => kerning.flatMap(Struct.get('rows')))),
                    verify: (rows, { text }) => {
                        const indices = rows.map(Struct.get('index'));
                        const pairs = rows.filter(({ index }) => text.startsWith('AV', index - 1));
                        assert.deepStrictEqual(indices, Array.dedupe(indices).toSorted(Order.Number));
                        assert.isNotEmpty(pairs);
                        assert.isTrue(pairs.every(({ kerning }) => kerning < 0));
                    },
                }),
            ],
        );
    });

    it('WOFF2 faces openFaces from their bytes', async ({ bench }) => {
        await Workload.measure(
            bench,
            [[FONTS.inter], Record.values(FONTS)].map((files) => [Math.sumPrecise(files.map(Struct.get('byteLength'))), files] as const),
            (workload) => [
                workload('FontLoader.open bytes', {
                    work: (files) => Effect.runPromise(FontLoader.use((loader) => Effect.forEach(files, (data) => loader.open(data))).pipe(Effect.provide(FontLoader.layer))),
                    verify: (faces, files) =>
                        assert.deepStrictEqual(
                            faces.map(({ sfnt: { data } }) => new DataView(data.buffer, data.byteOffset).getUint16(4)),
                            files.map((file) => file.readUInt16BE(12)),
                        ),
                    digest: (faces) => faces.map(({ glyphCount, unitsPerEm, axes }) => [glyphCount, unitsPerEm, axes.length]),
                }),
            ],
        );
    });

    it('static WOFF2 subsets of a variable face', async ({ bench }) => {
        await using runtime = ManagedRuntime.make(FontLoader.layer);
        const [loader, inter] = await runtime.runPromise(Effect.all([FontLoader, FACES.inter]));
        await Workload.measure(
            bench,
            [1, 9].map((count) => [count, Array.makeBy(count, (index) => 100 * (index + 1))] as const),
            (workload) => [
                workload('FontLoader.subset weights', {
                    work: (weights) => Effect.runPromise(Effect.forEach(weights, (value) => loader.subset(inter, { unicodes: { _tag: 'Text', text: passage('latin', 300) }, axes: { wght: { _tag: 'Pinned', value } }, glyphIds: 'retain' }))),
                    verify: (files, weights) => {
                        assert.strictEqual(files.length, weights.length);
                        assert.isTrue(
                            files.every((file) => {
                                const header = new DataView(file.buffer, file.byteOffset);
                                return header.getUint32(0) === 0x77_4f_46_32 && header.getUint32(8) === file.length && file.length < FONTS.inter.length;
                            }),
                        );
                    },
                }),
            ],
        );
    });
});
