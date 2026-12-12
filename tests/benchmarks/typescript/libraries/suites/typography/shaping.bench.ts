import { hash } from 'node:crypto';
import { once } from 'node:events';
import { isDeepStrictEqual } from 'node:util';
import { Worker } from 'node:worker_threads';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Clock, Duration, Effect, Option, Record, Schema, Struct } from 'effect';
import type { Buffer, Font } from 'harfbuzzjs';
import { describe, it } from 'vitest';
import { woff2Decode } from 'woff-lib/decode';
import { Wasm } from '#/suites/typography/wasm';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LENGTHS = Array.make(100, 2000, 20_000);

// --- [STATE] ---------------------------------------------------------------------------

const harfbuzz = await Effect.runPromise(Wasm.load(() => import('harfbuzzjs')));
const icu = await Effect.runPromise(Wasm.load(() => import('icu')));
const [{ FontStack }, { Subset }, { Variations }, { Outline }, { ShapedText }, { CharacterStyle }, { BidiInfo }, { TypographyCorpus }] = await Promise.all([
    import('@rasm/typography/font/stack'),
    import('@rasm/typography/font/subset'),
    import('@rasm/typography/font/variations'),
    import('@rasm/typography/shaping/outline'),
    import('@rasm/typography/shaping/shaped-text'),
    import('@rasm/typography/style/character'),
    import('@rasm/typography/text/bidi'),
    import('#/suites/typography/corpus'),
]);
const FONT_STYLE = CharacterStyle.make({ size: 12, weight: 540, features: { liga: 1, kern: 1 } });

// --- [MODELS] --------------------------------------------------------------------------

const ColdResult = Schema.Struct({ overriddenDuration: Schema.Finite.check(Schema.isGreaterThan(0)), proof: Schema.NonEmptyString });

// --- [OPERATIONS] ----------------------------------------------------------------------

const loadCold = (runtime: typeof Wasm.Runtime.Type) =>
    Effect.runPromise(
        Effect.gen(function* () {
            const started = yield* Clock.monotonicTimeNanos;
            const worker = yield* Effect.acquireRelease(
                Effect.sync(() => new Worker(new URL('./cold-load.worker.ts', import.meta.url), { workerData: runtime, execArgv: [] })),
                (held) => Effect.promise(() => held.terminate()),
            );
            const [result] = yield* Effect.promise<unknown>(() => once(worker, 'message')).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Schema.Tuple([ColdResult]))));
            const elapsed = Duration.nanos((yield* Clock.monotonicTimeNanos) - started);
            return { ...result, overriddenIterationCost: Duration.toMillis(elapsed) };
        }).pipe(Effect.scoped),
    );
const shapeRaw = (font: Font, buffer: Buffer, text: string) => {
    buffer.reset();
    buffer.addText(text);
    buffer.guessSegmentProperties();
    harfbuzz.module.shape(font, buffer);
    return Array.zipWith(buffer.getGlyphInfos(), buffer.getGlyphPositions(), ({ codepoint, cluster }, { xAdvance, yAdvance, xOffset, yOffset }) => ({ glyph: codepoint, cluster, xAdvance, yAdvance, xOffset, yOffset }));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Typography WASM shaping and segmentation', () => {
    it('loads fresh HarfBuzz and ICU WASM module graphs in isolated workers', async ({ bench }) => {
        await bench.compare(
            BenchmarkCase.async(bench, 'harfbuzz WASM cold module load (worker startup excluded)', { work: () => loadCold('harfbuzzjs'), validate: ({ proof }) => /^\d+\.\d+\.\d+/u.test(proof), fingerprint: Struct.get('proof') }),
            BenchmarkCase.async(bench, 'icu WASM cold module load (worker startup excluded)', { work: () => loadCold('icu'), validate: ({ proof }) => proof === '0,2,3,4,5,6,7', fingerprint: Struct.get('proof') }),
        );
    });

    it('shapes Latin, Naskh and Nastaliq in warm HarfBuzz buffers across corpus lengths', async ({ bench, onTestFinished }) => {
        const data = await Effect.runPromise(TypographyCorpus.read());
        const sources = {
            latin: { font: data.inter, corpus: TypographyCorpus.latin },
            naskh: { font: data.naskh, corpus: TypographyCorpus.persian },
            nastaliq: { font: data.nastaliq, corpus: TypographyCorpus.persian },
        };
        const sfnts = await Effect.runPromise(Effect.all(Record.map(sources, ({ font }) => Effect.promise(() => woff2Decode(font)))));
        const resources = new Map(
            Record.collect(sfnts, (script, sfnt) => {
                const blob = new harfbuzz.module.Blob(sfnt);
                const face = new harfbuzz.module.Face(blob, 0);
                const font = new harfbuzz.module.Font(face);
                const buffer = new harfbuzz.module.Buffer();
                return [script, { blob, face, font, buffer }] as const;
            }),
        );
        const handles = [...resources.values()].flatMap((entry) => Record.values(entry).map((handle) => new WeakRef(handle)));
        onTestFinished(async () => {
            resources.clear();
            await Effect.runPromise(Wasm.collect);
            Oracle.verify(
                'harfbuzz.warm-handles.released',
                handles.every((handle) => handle.deref() === undefined),
            );
        });
        const workloads = Array.map(LENGTHS, (length) =>
            Record.collect(sources, (script, { corpus }) => {
                const text = TypographyCorpus.text(corpus, length);
                const run = () => {
                    const { font, buffer } = Option.getOrThrow(Option.fromUndefinedOr(resources.get(script)));
                    return shapeRaw(font, buffer, text);
                };
                return {
                    run,
                    task: BenchmarkCase.sync(bench, `harfbuzz warm shape ${script} ${length} chars`, {
                        work: run,
                        validate: (glyphs) => glyphs.length > 0 && glyphs.every(({ glyph, cluster }) => glyph !== 0 && cluster >= 0 && cluster < text.length),
                    }),
                };
            }),
        );
        const capacity = await Effect.runPromise(
            Wasm.stable('harfbuzz.wasm.linear-memory-growth', harfbuzz.memory, () =>
                workloads.flat().forEach(({ run }) => {
                    run();
                }),
            ),
        );
        const rows = Array.map(workloads, (row) => row.map(Struct.get('task')));
        const results = await bench.compare(...rows.flat());
        Oracle.verify('harfbuzz.wasm.measured-memory-growth', harfbuzz.memory.buffer.byteLength === capacity);
        Oracle.scale(results, rows);
    });

    it('shapes mixed bidi text through production font fallback and variation resolution', { timeout: 300_000 }, async ({ bench }) => {
        const fonts = await Effect.runPromise(TypographyCorpus.read().pipe(Effect.flatMap(TypographyCorpus.open)));
        const stack = FontStack.of([fonts.inter], [fonts.naskh]);
        const rows = Array.map(LENGTHS, (length) => {
            const text = TypographyCorpus.text(TypographyCorpus.mixed, length);
            Oracle.verify(`shaped-text.${length}.coverage`, stack.missing(text, FONT_STYLE).length === 0);
            return [
                BenchmarkCase.sync(bench, `mixed RTL/LTR shaping + fallback ${length} chars`, {
                    work: () => {
                        const bidi = BidiInfo.of(text, Option.none());
                        return stack.runs(text, FONT_STYLE).flatMap(({ span, face, synthesis }) => {
                            const instance = Variations.font(face, FONT_STYLE, synthesis);
                            return bidi.runs(span).map(({ span: item, direction }) => ShapedText.of(instance, ShapedText.Run.make({ text, item: Option.some(item), direction: Option.some(direction) }), FONT_STYLE));
                        });
                    },
                    validate: (shaped) => new Set(shaped.map(({ direction }) => direction)).size > 1 && shaped.every(({ missing }) => missing.length === 0) && shaped.flatMap(({ glyphs }) => glyphs).every(({ glyph, cluster }) => glyph !== 0 && cluster >= 0 && cluster < text.length),
                    fingerprint: (shaped) => shaped.flatMap(({ glyphs }) => glyphs),
                }),
            ];
        });
        const results = await bench.compare(...rows.flat());
        Oracle.scale(results, rows);
    });

    it('builds outlines for display text with the production variable font and curve path APIs', async ({ bench }) => {
        const fonts = await Effect.runPromise(TypographyCorpus.read().pipe(Effect.flatMap(TypographyCorpus.open)));
        const rows = Array.map(Array.make('AVATAR WAVE', 'AVATAR WAVE TYPOGRAPHY ARCHITECTURAL DRAFTING OFFICE FLOOR PLAN'), (text) => {
            const shaped = ShapedText.of(fonts.serif, ShapedText.Run.make({ text }), FONT_STYLE);
            const placed = shaped.placed(Point.zero);
            return [
                BenchmarkCase.sync(bench, `outline display text ${text.length} chars`, {
                    work: () => Outline.text(placed, FONT_STYLE.size, fonts.serif),
                    validate: (path) => Option.isSome(path.bounds()) && path.contours.length > shaped.glyphs.length,
                    fingerprint: Struct.get('contours'),
                }),
            ];
        });
        const results = await bench.compare(...rows.flat());
        Oracle.scale(results, rows);
    });

    it('segments and visually reorders complete UTF-8 mixed-script paragraphs with warm ICU', async ({ bench }) => {
        const { Bidi, CaseMapper, GraphemeClusterSegmenter, LineSegmenter, Locale, WordSegmenter } = icu.module;
        const line = LineSegmenter.createAuto();
        const word = WordSegmenter.createAuto();
        const grapheme = new GraphemeClusterSegmenter();
        const bidi = new Bidi();
        const turkish = Locale.fromString('tr');
        const collectBeforeMeasurement = { beforeEach: () => Effect.runPromise(Wasm.collect) };
        const run = (text: string) => {
            const info = bidi.forText(text, Bidi.levelLtr());
            const levels = Array.makeBy(info.size, (index) => info.levelAt(index));
            return {
                lines: [...line.segment(text)],
                words: [...word.segment(text)],
                graphemes: [...grapheme.segment(text)],
                levels,
                visual: bidi.reorderVisual(levels).asSlice,
            };
        };
        const workloads = Array.map(LENGTHS, (length) => {
            const text = TypographyCorpus.text(TypographyCorpus.mixed, length);
            const turkishText = TypographyCorpus.text('İstanbul ışıltılı bir mimarlık arşivini barındırıyor. istanbul ve İzmir. ', length);
            const bytes = new TextEncoder().encode(text);
            Oracle.verify(`icu.${length}.utf8-input`, text.isWellFormed());
            const segment = () => run(text);
            const uppercase = () => CaseMapper.uppercaseWithCompiledData(turkishText, turkish);
            return [
                {
                    run: segment,
                    task: BenchmarkCase.sync(bench, `icu warm grapheme+word+line+bidi ${length} chars`, {
                        work: segment,
                        validate: (result) =>
                            [result.lines, result.words, result.graphemes].every((boundaries) => boundaries[0] === 0 && boundaries.at(-1) === text.length) && result.visual.length === bytes.length && new Set(result.visual).size === result.visual.length && result.levels.some((level) => Bidi.levelIsRtl(level)),
                        options: collectBeforeMeasurement,
                    }),
                },
                {
                    run: uppercase,
                    task: BenchmarkCase.sync(bench, `icu Turkish uppercase ${length} chars`, {
                        work: uppercase,
                        validate: (result) => result.length === turkishText.length && result.includes('İSTANBUL') && result === turkishText.toLocaleUpperCase('tr'),
                        options: collectBeforeMeasurement,
                    }),
                },
            ];
        });
        const capacity = await Effect.runPromise(
            Wasm.stable('icu.wasm.linear-memory-growth', icu.memory, () =>
                workloads.flat().forEach((workload) => {
                    workload.run();
                }),
            ),
        );
        const rows = Array.map(workloads, (row) => row.map(Struct.get('task')));
        const results = await bench.compare(...rows.flat());
        Oracle.verify('icu.wasm.measured-memory-growth', icu.memory.buffer.byteLength === capacity);
        Oracle.scale(results, rows);
    });

    it('decodes packaged WOFF2 and pins production variable-font subsets with retained WASM pages', async ({ bench }) => {
        const data = await Effect.runPromise(TypographyCorpus.read());
        const fonts = await Effect.runPromise(TypographyCorpus.open(data));
        const subsetter = await Effect.runPromise(Subset.pipe(Effect.provide(Subset.layer)));
        const plans = [
            { face: fonts.inter, source: data.inter, text: TypographyCorpus.latin, name: 'Inter' },
            { face: fonts.nastaliq, source: data.nastaliq, text: TypographyCorpus.persian, name: 'Nastaliq' },
        ].map(({ face, source, text, name }) => {
            const plan = Subset.Plan.make({ unicodes: { _tag: 'Text', text }, axes: { wght: { _tag: 'Pinned', value: 600 } }, container: 'woff2', glyphIds: 'retain' });
            return { face, source, name, text, subset: () => Effect.runPromise(Subset.file(face, plan).pipe(Effect.provideService(Subset, subsetter))) };
        });
        const handles = await Effect.runPromise(
            Effect.forEach(plans, ({ face, name, text, subset }) =>
                Effect.gen(function* () {
                    const encoded = yield* Effect.promise(subset);
                    const produced = yield* Effect.promise(() => woff2Decode(encoded));
                    Oracle.verify(`fonts.${name}.subset`, produced.byteLength < face.sfnt.data.byteLength);
                    const blob = new harfbuzz.module.Blob(produced);
                    const hbFace = new harfbuzz.module.Face(blob, 0);
                    Oracle.verify(`fonts.${name}.pin`, Record.isEmptyReadonlyRecord(hbFace.getAxisInfos()));
                    const buffer = new harfbuzz.module.Buffer();
                    const originalFont = face.instance({ wght: 600 });
                    const subFont = new harfbuzz.module.Font(hbFace);
                    const original = shapeRaw(originalFont, buffer, text);
                    const instanced = shapeRaw(subFont, buffer, text);
                    Oracle.verify(
                        `fonts.${name}.retained-glyphs`,
                        isDeepStrictEqual(
                            original.map(({ glyph, cluster }) => [glyph, cluster]),
                            instanced.map(({ glyph, cluster }) => [glyph, cluster]),
                        ),
                    );
                    Oracle.verify(
                        `fonts.${name}.pinned-advances`,
                        Array.zip(original, instanced).every(([before, after]) => Math.abs(before.xAdvance - after.xAdvance) <= 1 && Math.abs(before.yAdvance - after.yAdvance) <= 1),
                    );
                    return [blob, hbFace, originalFont, subFont, buffer].map((handle) => new WeakRef(handle));
                }),
            ),
        );
        await Effect.runPromise(Wasm.collect);
        Oracle.verify(
            'font-subset.shaping-handles.released',
            handles.flat().every((handle) => handle.deref() === undefined),
        );
        const cycle = () => Effect.runPromise(Effect.forEach(plans, ({ subset }) => Effect.promise(subset), { discard: true }));
        await cycle();
        const capacity = subsetter.wasm.memory.buffer.byteLength;
        await Effect.runPromise(
            Effect.forEach(
                Array.makeBy(32, (index) => index),
                () => Effect.promise(cycle),
                { discard: true },
            ),
        );
        Oracle.verify('font-subset.wasm.linear-memory-growth', subsetter.wasm.memory.buffer.byteLength === capacity);
        await bench.compare(
            ...plans.flatMap(({ face, source, name, subset }) => [
                BenchmarkCase.async(bench, `woff2 decode ${name}`, { work: () => woff2Decode(source), validate: (sfnt) => hash('sha256', sfnt) === hash('sha256', face.sfnt.data) }),
                BenchmarkCase.async(bench, `subset + pin variable ${name} wght=600 + encode WOFF2`, { work: subset, validate: (encoded) => encoded.byteLength > 0 }),
            ]),
        );
    });
});
