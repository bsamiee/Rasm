import { Workload } from '@rasm/bench/workload';
import { ConformanceReport } from '@rasm/pdf/conformance/report';
import { PdfDocument } from '@rasm/pdf/document';
import { Imposition } from '@rasm/pdf/prepress/imposition';
import { Array, Effect, Order, Struct } from 'effect';
import { PDFDocument } from 'mupdf';
import { assert, describe, it } from 'vitest';
import { samplePdf } from '#/sample-pdf';

// --- [VALUES] --------------------------------------------------------------------------

const SECTION = /\bS(?<page>\d+)\.\d+/gv;
const LATIN1 = new TextDecoder('latin1');

// --- [OPERATIONS] ----------------------------------------------------------------------

const sourcePages = (bytes: Uint8Array) => {
    const document = new PDFDocument(bytes);
    return Array.makeBy(document.countPages(), (index) => Array.dedupe([...document.loadPage(index).toStructuredText('preserve-whitespace').asText().matchAll(SECTION)].map(({ groups }) => Number(groups?.['page']))).toSorted(Order.Number));
};

const named = ({ compliant, findings }: ConformanceReport) => ({ compliant, clauses: Array.dedupe(Array.getSomes(findings.map(Struct.get('clause')))) });

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/pdf', () => {
    it('imposed, assembled, and validated books', { timeout: 900_000 }, ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context());
            const booklet = Imposition.make({ sheet: { width: 1200, height: 860 }, spacing: { bleed: 0, gutter: 0, margin: 0 }, scheme: Imposition.Scheme.cases.Booklet.make({ creep: 0.1 }) });
            const inputs = yield* Effect.forEach(
                [4, 40],
                Effect.fnUntraced(function* (pages: number) {
                    const document = yield* Effect.flatMap(samplePdf(pages), ({ bytes }) => PdfDocument.open(bytes));
                    const { document: archived } = yield* ConformanceReport.convert(document, '2b');
                    return [pages, { pages, document, archived }] as const;
                }),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('Imposition.impose pages', {
                        work: ({ document }) =>
                            booklet.impose(document).pipe(
                                Effect.flatMap((imposed) => imposed.bytes),
                                Effect.scoped,
                                run,
                            ),
                        verify: (output, { pages }) =>
                            assert.deepStrictEqual(
                                sourcePages(output),
                                Array.makeBy(pages / 2, (side) => [side + 1, pages - side]),
                            ),
                        digest: sourcePages,
                    }),
                    workload('Document.assemble linearized pages', {
                        work: ({ document }) =>
                            PdfDocument.assemble([{ document }, { document }]).pipe(
                                Effect.flatMap((assembled) => assembled.save({ linearize: true })),
                                Effect.scoped,
                                run,
                            ),
                        verify: (output, { pages }) => {
                            assert.deepStrictEqual(
                                sourcePages(output),
                                Array.makeBy(2 * pages, (index) => [(index % pages) + 1]),
                            );
                            assert.match(LATIN1.decode(output.subarray(0, 1024)), /\/Linearized\s+1\b/v);
                        },
                        digest: sourcePages,
                    }),
                    workload('ConformanceReport.validate conforming pages', { work: ({ archived }) => run(ConformanceReport.validate(archived, '2b')), verify: (report) => assert.deepStrictEqual(named(report), { compliant: true, clauses: [] }), digest: named }),
                    workload('ConformanceReport.validate pages without embedded fonts', {
                        work: ({ document }) => run(ConformanceReport.validate(document, '2b')),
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
