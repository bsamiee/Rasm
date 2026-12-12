import { hash } from 'node:crypto';
import { PDF, rgb } from '@libpdf/core';
import createQpdf from '@neslinesli93/qpdf-wasm';
import { Assembly } from '@rasm/pdf/assembly';
import { Kura } from '@rasm/pdf/conformance/kura';
import { Validation } from '@rasm/pdf/conformance/validation';
import { Inspection } from '@rasm/pdf/content/inspection';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { Imposition } from '@rasm/pdf/prepress/imposition';
import { Signatures } from '@rasm/pdf/protection/signatures';
import { BenchEnvironment } from '@rasm/testing/bench/environment';
import { HeapProfiler } from '@rasm/testing/bench/heap';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Prng } from '@rasm/testing/bench/prng';
import { Sink } from '@rasm/testing/bench/sink';
import { Array, Cause, DateTime, Effect, ManagedRuntime, Number, Option, Record, Struct } from 'effect';
import { describe, it, onTestFinished } from 'vitest';
import { PdfIdentity } from '#/suites/documents/identity';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PAGE_COUNTS = [10, 100];
const SHEET = { width: 1200, height: 860 };
const SPACING = Imposition.Spacing.make({ bleed: 0, gutter: 0, margin: 0 });
const SIGNING_TIME = DateTime.toDateUtc(DateTime.makeUnsafe('2025-01-01T00:00:00Z'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const textDigest = (lines: readonly string[]) => hash('sha256', lines.join(' ').trim().split(/\s+/u).toSorted().join(' '));

const samePages = (actual: readonly { readonly text: string }[], expected: readonly string[]) => actual.length === expected.length && Array.zip(actual, expected).every(([page, text]) => textDigest([page.text]) === textDigest([text]));

const buildSpecPdf = Effect.fnUntraced(function* (pages: number) {
    const rng = Prng.lcg(101);
    const sheets = Array.makeBy(pages, (pageIndex) =>
        Array.makeBy(8, (row) => {
            const code = (rng.nextUint32() % 9000) + 1000;
            const section = `S${pageIndex + 1}.${row + 1}`;
            return [`${section} L${code} steel gauge`, `${section} R${code + 7} detail note`];
        }),
    );
    const pdf = PDF.create();
    sheets.forEach((rows) => {
        const page = pdf.addPage({ width: 595, height: 842 });
        page.drawRectangle({ x: 36, y: 36, width: 523, height: 770, borderColor: rgb(0.2, 0.2, 0.2), borderWidth: 0.75 });
        page.drawRectangle({ x: 48, y: 740, width: 499, height: 48, color: rgb(0.15, 0.35, 0.65), opacity: 0.35 });
        rows.forEach((columns, row) => {
            const y = 700 - row * 66;
            page.drawRectangle({ x: 48, y: y - 12, width: 499, height: 40, borderColor: rgb(0.2, 0.2, 0.2), borderWidth: 0.4 });
            columns.forEach((line, column) => page.drawText(line, { x: 56 + column * 248, y, size: 10, color: rgb(0, 0, 0) }));
        });
    });
    const bytes = yield* Effect.promise(() => pdf.save());
    return { pages, bytes, text: sheets.map((rows) => rows.flat().join(' ')) };
});

const parseContent = Effect.fnUntraced(function* (bytes: Uint8Array) {
    const pdf = yield* Effect.promise(() => PDF.load(bytes));
    return pdf.extractText().map(({ text, lines }) => ({ text, lines: lines.length }));
});

const extractAndInspect = (bytes: Uint8Array) =>
    Document.open(bytes).pipe(
        Effect.flatMap((doc) =>
            Effect.forEach(Document.indices(doc), (index) =>
                Effect.all([Text.extract({ document: doc, index }, { order: 'Geometric' }), Inspection.inventory(doc, index)]).pipe(
                    Effect.map(([layout, inv]) => ({
                        text: layout.text(),
                        bounds: layout.blocks.filter(Text.Layout.Block.guards.Text).flatMap(({ lines }) => lines.map(({ bounds }) => bounds.width * bounds.height)),
                        strokes: inv.strokes.length,
                        transparent: inv.transparent(),
                        painted: Option.isSome(inv.painted),
                    })),
                ),
            ),
        ),
        Effect.scoped,
    );

const imposeBooklet = (bytes: Uint8Array) => Imposition.impose(bytes, { sheet: SHEET, spacing: SPACING, scheme: Imposition.Scheme.cases.Booklet.make({ creep: 0.1 }) });

const mergeAndLinearize = (bytes: Uint8Array) =>
    Assembly.merge([Assembly.Source.make({ bytes }), Assembly.Source.make({ bytes })]).pipe(
        Effect.flatMap((merged) =>
            Document.open(merged).pipe(
                Effect.flatMap((doc) => Document.save(doc, Document.WriteOptions.cases.Full.make({ linearize: true }))),
                Effect.scoped,
            ),
        ),
    );

const qpdfCheck = Effect.fnUntraced(function* (bytes: Uint8Array) {
    const qpdf = yield* Effect.promise(() =>
        createQpdf({
            print: () => undefined,
            printErr: () => undefined,
            quit: (_, thrown) => {
                throw thrown;
            },
            thisProgram: 'qpdf',
        }),
    );
    qpdf.FS.writeFile('document.pdf', bytes);
    return qpdf.callMain(['document.pdf', '--check']);
});

const pageCount = (bytes: Uint8Array) =>
    Document.open(bytes).pipe(
        Effect.map((doc) => doc.countPages()),
        Effect.scoped,
    );

const trailer = (bytes: Uint8Array) => /startxref\s+\d+\s+%%EOF\s*$/u.test(new TextDecoder().decode(bytes.subarray(-512)));

const outputFacts = (bytes: Uint8Array) => pageCount(bytes).pipe(Effect.map((pages) => [pages, trailer(bytes)]));

const verifyPdf = Effect.fnUntraced(function* (label: string, bytes: Uint8Array, pages: number) {
    Oracle.verify(label, (yield* pageCount(bytes)) === pages && trailer(bytes));
});

const archive = Effect.fnUntraced(function* (bytes: Uint8Array) {
    const converted = yield* Kura.use((kura) => kura.convert(bytes, Option.some('2b')));
    const report = yield* Validation.validate(converted.pdf, '2b');
    return { bytes: converted.pdf, ...report };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/pdf multi-regime workloads', () => {
    it('libpdf content-stream parsing', async ({ bench }) => {
        const fixtures = await Effect.runPromise(Effect.forEach(PAGE_COUNTS, buildSpecPdf));
        const verify = Effect.fnUntraced(function* ({ bytes, pages, text }: (typeof fixtures)[number]) {
            const parsed = yield* parseContent(bytes);
            Oracle.verify(`libpdf.parse.${pages}`, parsed.every(({ lines }) => lines >= 8) && samePages(parsed, text));
        });
        await Effect.runPromise(Effect.forEach(fixtures, verify));
        const registrations = fixtures.map(({ bytes, pages }) =>
            bench(`libpdf.content-parse ${pages}p`, async () => {
                const parsed = await Effect.runPromise(parseContent(bytes));
                Sink.consume(parsed.map(({ text, lines }) => [text, lines]));
            }),
        );
        const results = await bench.compare(...registrations);
        Oracle.scale(results, registrations);
        await Effect.runPromise(Effect.forEach(fixtures, verify));
    });

    it('MuPDF geometric text and painted-object inventory after WASM initialization', async ({ bench }) => {
        const fixtures = await Effect.runPromise(Effect.forEach([4, 32], buildSpecPdf));
        const verify = Effect.fnUntraced(function* ({ bytes, pages, text }: (typeof fixtures)[number]) {
            const result = yield* extractAndInspect(bytes);
            const inventoriesValid = result.every(({ bounds, strokes, painted, transparent }) => bounds.length >= 8 && bounds.every((area) => area > 0 && globalThis.Number.isFinite(area)) && strokes >= 9 && painted && transparent);
            Oracle.verify(`mupdf.inspect.${pages}`, inventoriesValid && samePages(result, text));
        });
        await Effect.runPromise(Effect.forEach(fixtures, verify));
        const registrations = fixtures.map(({ bytes, pages }) =>
            bench(`mupdf.extract+inventory warm ${pages}p`, async () => {
                const parsed = await Effect.runPromise(extractAndInspect(bytes));
                Sink.consume(parsed.map(({ text, bounds, strokes, painted, transparent }) => [text, Number.sumAll(bounds), strokes, painted, transparent]));
            }),
        );
        const results = await bench.compare(...registrations);
        await Effect.runPromise(Effect.forEach(fixtures, verify));
        Oracle.scale(results, registrations);
        const repetitions = 10;
        const run = Effect.forEach(
            Array.makeBy(repetitions, () => fixtures),
            (inputs) => Effect.forEach(inputs, ({ bytes }) => extractAndInspect(bytes), { discard: true }),
            { discard: true },
        ).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, 'closed MuPDF documents')));
        await Effect.runPromise(
            BenchEnvironment.measureAllocations()
                ? HeapProfiler.measure({ before: Effect.void, run, after: Effect.void, clear: Effect.sync(Sink.clear) }, repetitions * fixtures.length).pipe(
                      Effect.tap(({ retainedArrayBufferBytes }) => Effect.sync(() => Oracle.verify('mupdf retained ArrayBuffers after document close', retainedArrayBufferBytes <= 0, `${retainedArrayBufferBytes} bytes`))),
                  )
                : Effect.void,
        );
    });

    it('libpdf booklet and qpdf assembly linearization', async ({ bench }) => {
        const fixtures = await Effect.runPromise(Effect.forEach(PAGE_COUNTS, buildSpecPdf));
        const verify = Effect.fnUntraced(function* ({ bytes, pages, text }: (typeof fixtures)[number]) {
            const booklet = yield* imposeBooklet(bytes);
            const linearized = yield* mergeAndLinearize(bytes);
            yield* verifyPdf(`booklet.${pages}`, booklet, 2 * Math.ceil(pages / 4));
            const imposed = yield* parseContent(booklet);
            Oracle.verify(`booklet.text.${pages}`, textDigest(imposed.map(Struct.get('text'))) === textDigest(text));
            yield* verifyPdf(`assembly.${pages}`, linearized, pages * 2);
            Oracle.verify(`qpdf.linearized.${pages}`, /\/Linearized\s+1\b/u.test(new TextDecoder().decode(linearized.subarray(0, 1024))) && (yield* qpdfCheck(linearized)) === 0);
            return { pages, bytes, linearized };
        });
        const prepared = await Effect.runPromise(Effect.forEach(fixtures, verify));
        const registrations = prepared.map(({ bytes, pages, linearized }) => ({
            imposition: bench(`libpdf.imposition+open ${pages}p`, async () => Sink.consume(await Effect.runPromise(imposeBooklet(bytes).pipe(Effect.flatMap(outputFacts))))),
            linearize: bench(`mupdf.merge+qpdf.linearize+open (fresh WASM) ${pages}p`, async () => Sink.consume(await Effect.runPromise(mergeAndLinearize(bytes).pipe(Effect.flatMap(outputFacts))))),
            check: bench(`qpdf.check (fresh WASM) ${pages * 2}p`, async () => Sink.consume(await Effect.runPromise(qpdfCheck(linearized)))),
        }));
        const results = await bench.compare(...registrations.flatMap(Record.values));
        Oracle.scale(
            results,
            registrations.map(({ imposition }) => imposition),
        );
        Oracle.scale(
            results,
            registrations.map(({ linearize }) => linearize),
        );
        await Effect.runPromise(Effect.forEach(fixtures, verify));
    });

    it('PAdES B-B signature preparation and signing', async ({ bench }) => {
        const fixtures = await Effect.runPromise(Effect.forEach(PAGE_COUNTS, buildSpecPdf));
        const { der, signer } = await Effect.runPromise(PdfIdentity());
        const sign = (bytes: Uint8Array) => Signatures.sign(bytes, { signer, fieldName: 'Approval', level: 'B-B', signingTime: SIGNING_TIME });
        const verify = Effect.fnUntraced(function* ({ bytes, pages }: (typeof fixtures)[number]) {
            const signed = yield* sign(bytes);
            yield* verifyPdf(`pades.pages.${pages}`, signed, pages);
            const fields = yield* Signatures.list(signed);
            const report = yield* Signatures.verify(signed, { anchors: [der] });
            Oracle.verify(
                `pades.signature.${pages}`,
                fields.length === 1 &&
                    fields.some((field) => Signatures.Field.guards.Signed(field) && field.field === 'Approval' && field.subFilter === 'ETSI.CAdES.detached' && field.byteRange[0] === 0 && field.byteRange[2] + field.byteRange[3] === signed.length) &&
                    Signatures.History.guards.Valid(report.history) &&
                    report.signatures.length === 1 &&
                    report.signatures.every(({ intact, chain }) => intact && chain === 'Trusted'),
            );
        });
        await Effect.runPromise(Effect.forEach(fixtures, verify));
        const registrations = fixtures.map(({ bytes, pages }) => bench(`libpdf.pades-b-b+open ${pages}p`, async () => Sink.consume(await Effect.runPromise(sign(bytes).pipe(Effect.flatMap(outputFacts))))));
        const results = await bench.compare(...registrations);
        Oracle.scale(results, registrations);
        await Effect.runPromise(Effect.forEach(fixtures, verify));
    });

    it('PDF/A-2b conversion and validation: fresh Kura instance vs cached service', async ({ bench }) => {
        const fixtures = await Effect.runPromise(Effect.forEach([2, 12], buildSpecPdf));
        const runtime = ManagedRuntime.make(Kura.layerWasm);
        onTestFinished(() => runtime.dispose());

        const regimes = {
            'fresh-instance': (bytes: Uint8Array) => Effect.runPromise(archive(bytes).pipe(Effect.provide(Kura.layerWasm))),
            warm: (bytes: Uint8Array) => runtime.runPromise(archive(bytes)),
        };
        const verify = Effect.fnUntraced(function* ({ bytes, pages }: (typeof fixtures)[number]) {
            yield* Effect.forEach(Record.values(regimes), (run) =>
                Effect.promise(() => run(bytes)).pipe(
                    Effect.tap((converted) => verifyPdf(`pdfa.pages.${pages}`, converted.bytes, pages)),
                    Effect.tap((converted) => Effect.sync(() => Oracle.verify(`pdfa.conformance.${pages}`, converted.compliant))),
                ),
            );
        });
        await Effect.runPromise(Effect.forEach(fixtures, verify));
        const registrations = fixtures.map(({ bytes, pages }) =>
            Record.map(regimes, (run, regime) =>
                bench(`kura.pdfa2b ${regime} ${pages}p`, async () => {
                    const converted = await run(bytes);
                    Sink.consume([await Effect.runPromise(outputFacts(converted.bytes)), converted.compliant, converted.findings.length]);
                }),
            ),
        );
        const results = await bench.compare(...registrations.flatMap(Record.values));
        Oracle.scale(
            results,
            registrations.map(({ warm }) => warm),
        );
        await Effect.runPromise(Effect.forEach(fixtures, verify));
    });
});
