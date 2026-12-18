import { readFileSync } from 'node:fs';
import { Workload } from '@rasm/bench/workload';
import { Face } from '@rasm/typography/font/face';
import { Array, Effect, identity, Layer, Order, Record, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { Buffer, shape } from 'harfbuzzjs';
import { assert, describe, it } from 'vitest';
import { coldLoad } from '#/cold-load';
import { passage } from '#/passage';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCRIPTS = {
    latin: { font: import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2'), text: 'latin', order: Order.Number },
    naskh: { font: import.meta.resolve('@fontsource-variable/noto-naskh-arabic/files/noto-naskh-arabic-arabic-wght-normal.woff2'), text: 'persian', order: Order.flip(Order.Number) },
    nastaliq: { font: import.meta.resolve('@fontsource-variable/noto-nastaliq-urdu/files/noto-nastaliq-urdu-arabic-wght-normal.woff2'), text: 'persian', order: Order.flip(Order.Number) },
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('harfbuzzjs', () => {
    it('module load in a fresh worker', async ({ bench }) => {
        await Workload.measure(bench, [[1, 'harfbuzzjs']], (workload) => [workload('harfbuzz.import modules', { work: coldLoad, verify: ({ exported }) => assert.includeMembers([...exported], Struct.keys({ Buffer, shape })), digest: Struct.get('exported') })]);
    });

    it('Latin, Naskh, and Nastaliq shaping', async ({ bench }) => {
        const fonts = await Effect.runPromise(Effect.all(Record.map(SCRIPTS, ({ font }) => Face.open(Face.Source.make({ data: readFileSync(new URL(font)) })))).pipe(Effect.provide(Layer.provideMerge(Face.layer(3), Digest.layerWebCrypto))));
        const buffer = new Buffer();
        await Workload.measure(
            bench,
            [100, 20_000].map((length) => [length, Record.map(SCRIPTS, ({ text }) => passage(text, length))] as const),
            (workload) =>
                Struct.keys(SCRIPTS).map((script) =>
                    workload(`harfbuzz.shape ${script} chars`, {
                        work: (texts) => {
                            buffer.reset();
                            buffer.addText(texts[script]);
                            buffer.guessSegmentProperties();
                            shape(fonts[script].font, buffer);
                            return Array.zipWith(buffer.getGlyphInfos(), buffer.getGlyphPositions(), ({ codepoint, cluster }, { xAdvance, yAdvance, xOffset, yOffset }) => ({ glyph: codepoint, cluster, xAdvance, yAdvance, xOffset, yOffset }));
                        },
                        verify: (glyphs, texts) => {
                            const clusters = glyphs.map(Struct.get('cluster'));
                            assert.isTrue(glyphs.every(({ glyph }) => glyph !== 0));
                            assert.deepStrictEqual(clusters, clusters.toSorted(SCRIPTS[script].order));
                            assert.isTrue(clusters.includes(0) && clusters.every((cluster) => cluster < texts[script].length));
                        },
                        cost: identity,
                    }),
                ),
        );
    });
});
