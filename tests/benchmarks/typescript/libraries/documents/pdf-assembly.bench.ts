import { Workload } from '@rasm/bench/workload';
import { Assembly } from '@rasm/pdf/assembly';
import { Kura } from '@rasm/pdf/conformance/kura';
import { Validation } from '@rasm/pdf/conformance/validation';
import { Document } from '@rasm/pdf/document';
import { Imposition } from '@rasm/pdf/prepress/imposition';
import { Array, Effect, Option, Order, Struct } from 'effect';
import { assert, describe, it } from 'vitest';
import { samplePdf } from '#/sample-pdf';

// --- [VALUES] --------------------------------------------------------------------------

const SECTION = /\bS(?<page>\d+)\.\d+/gv;
const LATIN1 = new TextDecoder('latin1');
const SHEET = { width: 1200, height: 860 };

// --- [OPERATIONS] ----------------------------------------------------------------------

const sourcePages = (engine: Effect.Success<typeof Document.mupdf>, bytes: Uint8Array) => {
    const document = engine.PDFDocument.openDocument(bytes);
    return Array.makeBy(document.countPages(), (index) => Array.dedupe([...document.loadPage(index).toStructuredText('preserve-whitespace').asText().matchAll(SECTION)].map(({ groups }) => Number(groups?.['page']))).toSorted(Order.Number));
};

const unchanged = (pages: number) => Array.makeBy(pages, (index) => [index + 1]);

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/pdf', () => {
    it('booklet imposition and merged linearized assembly', { timeout: 900_000 }, ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context());
            const engine = yield* Document.mupdf;
            const inputs = yield* Effect.forEach([4, 40], (pages) => Effect.map(samplePdf(pages), ({ bytes }) => [pages, { pages, bytes }] as const));
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('Imposition.impose pages', {
                        work: ({ bytes }) => run(Imposition.impose(bytes, { sheet: SHEET, spacing: Imposition.Spacing.make({ bleed: 0, gutter: 0, margin: 0 }), scheme: Imposition.Scheme.cases.Booklet.make({ creep: 0.1 }) })),
                        verify: (output, { pages }) =>
                            assert.deepStrictEqual(
                                sourcePages(engine, output),
                                Array.makeBy(pages / 2, (side) => [side + 1, pages - side]),
                            ),
                        digest: (output) => sourcePages(engine, output),
                    }),
                    workload('Assembly.merge linearized pages', {
                        work: ({ bytes }) => run(Assembly.merge([Assembly.Source.make({ bytes }), Assembly.Source.make({ bytes })], Document.WriteOptions.cases.Full.make({ linearize: true }))),
                        verify: (output, { pages }) => {
                            assert.deepStrictEqual(sourcePages(engine, output), [...unchanged(pages), ...unchanged(pages)]);
                            assert.match(LATIN1.decode(output.subarray(0, 1024)), /\/Linearized\s+1\b/v);
                        },
                        digest: (output) => sourcePages(engine, output),
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it('PDF/A-2b validation', { timeout: 900_000 }, ({ bench }) =>
        Effect.gen(function* () {
            const context = Kura.context(yield* Kura.make());
            const run = Effect.runPromiseWith(context);
            const inputs = yield* Effect.forEach([4, 40], (pages) =>
                samplePdf(pages).pipe(
                    Effect.flatMap(({ bytes }) =>
                        Effect.map(
                            Kura.use((kura) => kura.convert(bytes, Option.some('2b'))),
                            ({ pdf }) => [pages, { archived: pdf, unembedded: bytes }] as const,
                        ),
                    ),
                ),
            ).pipe(Effect.provideContext(context));
            const named = ({ compliant, findings }: Effect.Success<ReturnType<typeof Validation.validate>>) => ({ compliant, clauses: Array.dedupe(Array.getSomes(findings.map(Struct.get('clause')))) });
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('Validation.validate conforming pages', { work: ({ archived }) => run(Validation.validate(archived, '2b')), verify: (report) => assert.deepStrictEqual(named(report), { compliant: true, clauses: [] }), digest: named }),
                    workload('Validation.validate pages without embedded fonts', {
                        work: ({ unembedded }) => run(Validation.validate(unembedded, '2b')),
                        verify: (report) => {
                            const { compliant, clauses } = named(report);
                            assert.isFalse(compliant);
                            assert.include(clauses, '6.2.11.4.1');
                        },
                        digest: named,
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );
});
