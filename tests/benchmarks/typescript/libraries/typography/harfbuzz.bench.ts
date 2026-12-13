import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, Option, Record, Struct } from 'effect';
import { assert, describe, it } from 'vitest';
import { Wasm } from '#/wasm';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(100, 20_000);

// --- [STATE] ---------------------------------------------------------------------------

const harfbuzz = await Effect.runPromise(Wasm.load(() => import('harfbuzzjs')));
const { TypographyCorpus } = await import('#/corpus');

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/harfbuzz', () => {
    it('loads the HarfBuzz WASM module graph in a fresh worker', async ({ bench }) => {
        await bench.compare(
            BenchmarkCase.async(bench, 'harfbuzz.load cold', {
                work: () => Effect.runPromise(Wasm.cold('harfbuzzjs')),
                validate: ({ proof }) => assert.match(proof, /^\d+\.\d+\.\d+/u),
                fingerprint: Struct.get('proof'),
            }),
        );
    });

    it('shapes Latin, Naskh and Nastaliq in warm buffers', async ({ bench, onTestFinished }) => {
        const fonts = await Effect.runPromise(TypographyCorpus.read().pipe(Effect.flatMap(TypographyCorpus.open)));
        const sources = {
            latin: { face: fonts.inter, corpus: TypographyCorpus.latin },
            naskh: { face: fonts.naskh, corpus: TypographyCorpus.persian },
            nastaliq: { face: fonts.nastaliq, corpus: TypographyCorpus.persian },
        };
        const resources = new Map(
            Record.collect(sources, (script, { face: { sfnt } }) => {
                const blob = new harfbuzz.module.Blob(sfnt.data);
                const face = new harfbuzz.module.Face(blob, sfnt.index);
                const font = new harfbuzz.module.Font(face);
                const buffer = new harfbuzz.module.Buffer();
                return [script, { blob, face, font, buffer }] as const;
            }),
        );
        const handles = [...resources.values()].flatMap((entry) => Record.values(entry).map((handle) => new WeakRef(handle)));
        onTestFinished(async () => {
            resources.clear();
            await Effect.runPromise(Wasm.collect);
            assert.isTrue(handles.every((handle) => handle.deref() === undefined));
        });
        const workloads = Array.map(SIZES, (length) =>
            Record.collect(sources, (script, { corpus }) => {
                const text = TypographyCorpus.text(corpus, length);
                const run = () => {
                    const { font, buffer } = Option.getOrThrow(Option.fromUndefinedOr(resources.get(script)));
                    buffer.reset();
                    buffer.addText(text);
                    buffer.guessSegmentProperties();
                    harfbuzz.module.shape(font, buffer);
                    return Array.zipWith(buffer.getGlyphInfos(), buffer.getGlyphPositions(), ({ codepoint, cluster }, { xAdvance, yAdvance, xOffset, yOffset }) => ({ glyph: codepoint, cluster, xAdvance, yAdvance, xOffset, yOffset }));
                };
                return {
                    run,
                    task: BenchmarkCase.sync(bench, `harfbuzz.shape ${script} ${length} chars`, {
                        work: run,
                        validate: (glyphs) => {
                            assert.isNotEmpty(glyphs);
                            assert.isTrue(glyphs.every(({ glyph, cluster }) => glyph !== 0 && cluster >= 0 && cluster < text.length));
                        },
                    }),
                };
            }),
        );
        const capacity = await Effect.runPromise(
            Wasm.stable(harfbuzz.memory, () =>
                workloads.flat().forEach(({ run }) => {
                    run();
                }),
            ),
        );
        await Oracle.scale(
            bench,
            Array.map(workloads, (row) => row.map(Struct.get('task'))),
        );
        assert.strictEqual(harfbuzz.memory.buffer.byteLength, capacity);
    });
});
