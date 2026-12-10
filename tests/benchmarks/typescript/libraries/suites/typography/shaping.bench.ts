import { createHash } from 'node:crypto';
import { once } from 'node:events';
import { Worker } from 'node:worker_threads';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Sink } from '@rasm/testing/bench/sink';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Clock, Duration, Effect, Formatter, Number, Option, Record, Schema } from 'effect';
import type { Buffer, Font } from 'harfbuzzjs';
import { describe, it } from 'vitest';
import { woff2Decode } from 'woff-lib/decode';
import { Wasm } from '#/suites/typography/wasm';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LENGTHS = [100, 2000, 20_000];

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

const exactDigest = (value: unknown) => Sink.digest(Formatter.formatJson(value));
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
            return { overriddenDuration: result.overriddenDuration, overriddenIterationCost: Duration.toMillis(elapsed), proof: Sink.consume(result.proof) };
        }).pipe(Effect.scoped),
    );
const shapeRaw = (font: Font, buffer: Buffer, text: string) => {
    buffer.reset();
    buffer.addText(text);
    buffer.guessSegmentProperties();
    harfbuzz.module.shape(font, buffer);
    return Array.zipWith(buffer.getGlyphInfos(), buffer.getGlyphPositions(), ({ codepoint, cluster }, { xAdvance, yAdvance, xOffset, yOffset }) => ({ glyph: codepoint, cluster, xAdvance, yAdvance, xOffset, yOffset }));
};
const shapeMixed = (stack: ReturnType<typeof FontStack.of>, text: string) => {
    const bidi = BidiInfo.of(text, Option.none());
    return stack.runs(text, FONT_STYLE).flatMap(({ span, face, synthesis }) => {
        const instance = Variations.font(face, FONT_STYLE, synthesis);
        return bidi.runs(span).map(({ span: item, direction }) => ShapedText.of(instance, ShapedText.Run.make({ text, item: Option.some(item), direction: Option.some(direction) }), FONT_STYLE));
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Typography WASM shaping and segmentation', () => {
    it('loads fresh HarfBuzz and ICU WASM module graphs in isolated workers', async ({ bench }) => {
        const [coldHarfBuzz, coldIcu] = await Promise.all([loadCold('harfbuzzjs'), loadCold('icu')]);
        Oracle.verify('cold.harfbuzz.version', /^\d+\.\d+\.\d+/u.test(coldHarfBuzz.proof));
        Oracle.verify('cold.icu.graphemes', coldIcu.proof === '0,2,3,4,5,6,7');
        await bench.compare(
            bench('harfbuzz WASM cold module load (worker startup excluded)', () => loadCold('harfbuzzjs')),
            bench('icu WASM cold module load (worker startup excluded)', () => loadCold('icu')),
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
        const groups = Record.toEntries(sources).map(([script, { corpus }]) =>
            LENGTHS.map((length) => {
                const text = TypographyCorpus.text(corpus, length);
                const run = () => {
                    const { font, buffer } = Option.getOrThrow(Option.fromUndefinedOr(resources.get(script)));
                    return shapeRaw(font, buffer, text);
                };
                const glyphs = run();
                Oracle.verify(`harfbuzz.${script}.${length}.glyphs`, glyphs.length > 0 && glyphs.every(({ glyph, cluster }) => glyph !== 0 && cluster >= 0 && cluster < text.length));
                return { run, task: bench(`harfbuzz warm shape ${script} ${length} chars`, () => Sink.consume(run())) };
            }),
        );
        const workloads = groups.flat();
        const capacity = await Effect.runPromise(
            Wasm.stable('harfbuzz.wasm.linear-memory-growth', harfbuzz.memory, () =>
                workloads.forEach(({ run }) => {
                    run();
                }),
            ),
        );
        const results = await bench.compare(...workloads.map(({ task }) => task));
        Oracle.verify('harfbuzz.wasm.measured-memory-growth', harfbuzz.memory.buffer.byteLength === capacity);
        groups.forEach((group) =>
            Oracle.scale(
                results,
                group.map(({ task }) => task),
            ),
        );
    });

    it('shapes mixed bidi text through production font fallback and variation resolution', { timeout: 300_000 }, async ({ bench }) => {
        const fonts = await Effect.runPromise(TypographyCorpus.read().pipe(Effect.flatMap(TypographyCorpus.open)));
        const stack = FontStack.of([fonts.inter], [fonts.naskh]);
        const registrations = LENGTHS.map((length) => {
            const text = TypographyCorpus.text(TypographyCorpus.mixed, length);
            const shaped = shapeMixed(stack, text);
            Oracle.verify(`shaped-text.${length}.coverage`, stack.missing(text, FONT_STYLE).length === 0 && shaped.every(({ missing }) => missing.length === 0));
            Oracle.verify(`shaped-text.${length}.directions`, new Set(shaped.map(({ direction }) => direction)).size > 1);
            const expectedCount = Number.sumAll(shaped.map(({ glyphs }) => glyphs.length));
            return BenchmarkCase.sync(bench, `mixed RTL/LTR shaping + fallback ${length} chars`, {
                work: () => shapeMixed(stack, text).flatMap(({ glyphs }) => glyphs),
                validate: (actual) => actual.length === expectedCount && actual.every(({ glyph, cluster }) => glyph !== 0 && cluster >= 0 && cluster < text.length),
                fingerprint: Formatter.formatJson,
            });
        });
        const results = await bench.compare(...registrations);
        Oracle.scale(results, registrations);
    });

    it('builds outlines for display text with the production variable font and curve path APIs', async ({ bench }) => {
        const fonts = await Effect.runPromise(TypographyCorpus.read().pipe(Effect.flatMap(TypographyCorpus.open)));
        const texts = ['AVATAR WAVE', 'AVATAR WAVE TYPOGRAPHY ARCHITECTURAL DRAFTING OFFICE FLOOR PLAN'] as const;
        const registrations = texts.map((text) => {
            const shaped = ShapedText.of(fonts.serif, ShapedText.Run.make({ text }), FONT_STYLE);
            const placed = shaped.placed(Point.zero);
            const run = () => Outline.text(placed, FONT_STYLE.size, fonts.serif);
            const path = run();
            Oracle.verify(`outline.${text.length}.bounds`, Option.isSome(path.bounds()) && path.contours.length > shaped.glyphs.length);
            return bench(`outline display text ${text.length} chars`, () => Sink.consume(run().contours));
        });
        const results = await bench.compare(...registrations);
        Oracle.scale(results, registrations);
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
        const segments = LENGTHS.map((length) => {
            const text = TypographyCorpus.text(TypographyCorpus.mixed, length);
            const encoder = new TextEncoder();
            const bytes = encoder.encode(text);
            const destination = new Uint8Array(bytes.length);
            const { read, written } = encoder.encodeInto(text, destination);
            Oracle.verify(`icu.${length}.utf8-input`, read === text.length && written === bytes.length && bytes.every((byte, index) => byte === destination[index]), `${read}/${text.length} code units; ${written}/${bytes.length} bytes`);
            const result = run(text);
            Oracle.verify(
                `icu.${length}.boundaries`,
                [result.lines, result.words, result.graphemes].every((boundaries) => boundaries[0] === 0 && boundaries.at(-1) === text.length),
            );
            Oracle.verify(`icu.${length}.bidi`, result.visual.length === new TextEncoder().encode(text).length && new Set(result.visual).size === result.visual.length && result.levels.some((level) => Bidi.levelIsRtl(level)));
            return { run: () => run(text), task: bench(`icu warm grapheme+word+line+bidi ${length} chars`, collectBeforeMeasurement, () => Sink.consume(run(text))) };
        });
        const uppercases = LENGTHS.map((length) => {
            const text = TypographyCorpus.text('İstanbul ışıltılı bir mimarlık arşivini barındırıyor. istanbul ve İzmir. ', length);
            const uppercase = () => CaseMapper.uppercaseWithCompiledData(text, turkish);
            const result = uppercase();
            Oracle.verify(`icu.turkish.case.${length}`, result.length === text.length && result.includes('İSTANBUL') && result === text.toLocaleUpperCase('tr'));
            return { run: uppercase, task: bench(`icu Turkish uppercase ${length} chars`, collectBeforeMeasurement, () => Sink.consume(uppercase())) };
        });
        const workloads = [...segments, ...uppercases];
        const capacity = await Effect.runPromise(
            Wasm.stable('icu.wasm.linear-memory-growth', icu.memory, () =>
                workloads.forEach((workload) => {
                    workload.run();
                }),
            ),
        );
        const results = await bench.compare(...workloads.map(({ task }) => task));
        Oracle.verify('icu.wasm.measured-memory-growth', icu.memory.buffer.byteLength === capacity);
        Oracle.scale(
            results,
            segments.map(({ task }) => task),
        );
        Oracle.scale(
            results,
            uppercases.map(({ task }) => task),
        );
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
            return { face, name, text, subset: () => Effect.runPromise(Subset.file(face, plan).pipe(Effect.provideService(Subset, subsetter))), decode: () => woff2Decode(source) };
        });
        const handles = await Effect.runPromise(
            Effect.forEach(plans, ({ face, name, text, subset, decode }) =>
                Effect.gen(function* () {
                    const [sfnt, encoded] = yield* Effect.all([Effect.promise(decode), Effect.promise(subset)]);
                    const produced = yield* Effect.promise(() => woff2Decode(encoded));
                    const pinned = yield* Effect.promise(subset);
                    Oracle.verify(`fonts.${name}.sfnt`, createHash('sha256').update(sfnt).digest('hex') === createHash('sha256').update(face.sfnt.data).digest('hex'));
                    Oracle.verify(`fonts.${name}.subset`, encoded.byteLength > 0 && produced.byteLength < sfnt.byteLength && createHash('sha256').update(encoded).digest('hex') === createHash('sha256').update(pinned).digest('hex'));
                    const blob = new harfbuzz.module.Blob(produced);
                    const hbFace = new harfbuzz.module.Face(blob, 0);
                    Oracle.verify(`fonts.${name}.pin`, Record.isEmptyReadonlyRecord(hbFace.getAxisInfos()));
                    const buffer = new harfbuzz.module.Buffer();
                    const originalFont = face.instance({ wght: 600 });
                    const subFont = new harfbuzz.module.Font(hbFace);
                    const original = shapeRaw(originalFont, buffer, text);
                    const instanced = shapeRaw(subFont, buffer, text);
                    Oracle.verify(`fonts.${name}.retained-glyphs`, original.length === instanced.length && exactDigest(original.map(({ glyph, cluster }) => [glyph, cluster])) === exactDigest(instanced.map(({ glyph, cluster }) => [glyph, cluster])));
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
        await bench.compare(...plans.flatMap(({ name, decode, subset }) => [bench(`woff2 decode ${name}`, async () => Sink.consume(await decode())), bench(`subset + pin variable ${name} wght=600 + encode WOFF2`, async () => Sink.consume(await subset()))]));
    });
});
