import { hash } from 'node:crypto';
import { CryptoKeySigner, PDF, rgb } from '@libpdf/core';
import createQpdf from '@neslinesli93/qpdf-wasm';
import { Assembly } from '@rasm/pdf/assembly';
import { Kura } from '@rasm/pdf/conformance/kura';
import { Validation } from '@rasm/pdf/conformance/validation';
import { Inspection } from '@rasm/pdf/content/inspection';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { Imposition } from '@rasm/pdf/prepress/imposition';
import { Signatures } from '@rasm/pdf/protection/signatures';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { BenchEnvironment } from '@rasm/testing/bench/environment';
import { HeapProfiler } from '@rasm/testing/bench/heap';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Integer, Utf8String } from 'asn1js';
import { Array, Cause, DateTime, Effect, ManagedRuntime, Number, Option, Record, Struct } from 'effect';
import { AttributeTypeAndValue, Certificate, RelativeDistinguishedNames, Time } from 'pkijs';
import { assert, describe, it, onTestFinished, type RandomSource } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PAGE_COUNTS = Array.make(10, 100);
const SHEET = { width: 1200, height: 860 };
const SPACING = Imposition.Spacing.make({ bleed: 0, gutter: 0, margin: 0 });
const SIGNING_TIME = DateTime.toDateUtc(DateTime.makeUnsafe('2025-01-01T00:00:00Z'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const textDigest = (lines: readonly string[]) => hash('sha256', lines.join(' ').trim().split(/\s+/u).toSorted().join(' '));

const assertPages = (actual: readonly { readonly text: string }[], expected: readonly string[]) =>
    assert.deepStrictEqual(
        actual.map(({ text }) => textDigest([text])),
        expected.map((text) => textDigest([text])),
    );

const buildSpecPdf = Effect.fnUntraced(function* (pages: number, random: RandomSource) {
    const source = random.fork(`${pages}p`);
    const sheets = Array.makeBy(pages, (pageIndex) =>
        Array.makeBy(8, (row) => {
            const code = source.int(1000, 9999);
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

const describeOutput = (bytes: Uint8Array) =>
    Document.open(bytes).pipe(
        Effect.map((doc) => doc.countPages()),
        Effect.scoped,
        Effect.map((pageCount) => ({ bytes, pageCount, intact: /startxref\s+\d+\s+%%EOF\s*$/u.test(new TextDecoder().decode(bytes.subarray(-512))) })),
    );

const archive = Effect.fnUntraced(function* (bytes: Uint8Array) {
    const converted = yield* Kura.use((kura) => kura.convert(bytes, Option.some('2b')));
    const report = yield* Validation.validate(converted.pdf, '2b');
    return { bytes: converted.pdf, ...report };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/pdf multi-regime workloads', () => {
    it('libpdf content-stream parsing', async ({ bench, random }) => {
        const fixtures = await Effect.runPromise(Effect.forEach(PAGE_COUNTS, (pages) => buildSpecPdf(pages, random)));
        const registrations = Array.map(fixtures, ({ bytes, pages, text }) => [
            BenchmarkCase.async(bench, `libpdf.content-parse ${pages}p`, {
                work: () => Effect.runPromise(parseContent(bytes)),
                validate: (parsed) => {
                    assert.isTrue(parsed.every(({ lines }) => lines >= 8));
                    assertPages(parsed, text);
                },
                fingerprint: (parsed) => parsed.map((page) => [page.text, page.lines]),
            }),
        ]);
        await Oracle.scale(bench, registrations);
    });

    it('MuPDF geometric text and painted-object inventory after WASM initialization', async ({ bench, random }) => {
        const fixtures = await Effect.runPromise(Effect.forEach(Array.make(4, 32), (pages) => buildSpecPdf(pages, random)));
        const registrations = Array.map(fixtures, ({ bytes, pages, text }) => [
            BenchmarkCase.async(bench, `mupdf.extract+inventory warm ${pages}p`, {
                work: () => Effect.runPromise(extractAndInspect(bytes)),
                validate: (inspected) => {
                    assert.isTrue(inspected.every(({ bounds }) => bounds.length >= 8 && bounds.every((area) => area > 0 && globalThis.Number.isFinite(area))));
                    assert.isTrue(inspected.every(({ strokes, painted, transparent }) => strokes >= 9 && painted && transparent));
                    assertPages(inspected, text);
                },
                fingerprint: (inspected) => inspected.map((page) => [page.text, Number.sumAll(page.bounds), page.strokes, page.painted, page.transparent]),
            }),
        ]);
        await Oracle.scale(bench, registrations);
        const repetitions = 10;
        const run = Effect.forEach(
            Array.makeBy(repetitions, () => fixtures),
            (inputs) => Effect.forEach(inputs, ({ bytes }) => extractAndInspect(bytes), { discard: true }),
            { discard: true },
        ).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, 'closed MuPDF documents')));
        await Effect.runPromise(BenchEnvironment.measureAllocations() ? HeapProfiler.measure({ run }, repetitions * fixtures.length).pipe(Effect.tap(({ retainedArrayBufferBytes }) => Effect.sync(() => assert.isAtMost(retainedArrayBufferBytes, 0)))) : Effect.void);
    });

    it('libpdf booklet and qpdf assembly linearization', async ({ bench, random }) => {
        const fixtures = await Effect.runPromise(
            Effect.forEach(
                PAGE_COUNTS,
                Effect.fnUntraced(function* (pages: number) {
                    const { bytes, text } = yield* buildSpecPdf(pages, random);
                    const imposed = yield* imposeBooklet(bytes).pipe(Effect.flatMap(parseContent));
                    assert.strictEqual(textDigest(imposed.map(Struct.get('text'))), textDigest(text));
                    return { pages, bytes, linearized: yield* mergeAndLinearize(bytes) };
                }),
            ),
        );
        const registrations = Array.map(fixtures, ({ bytes, pages, linearized }) => ({
            scaled: [
                BenchmarkCase.async(bench, `libpdf.imposition+open ${pages}p`, {
                    work: () => Effect.runPromise(imposeBooklet(bytes).pipe(Effect.flatMap(describeOutput))),
                    validate: ({ pageCount, intact }) => assert.deepStrictEqual({ pageCount, intact }, { pageCount: 2 * Math.ceil(pages / 4), intact: true }),
                    fingerprint: ({ pageCount, intact }) => [pageCount, intact],
                }),
                BenchmarkCase.async(bench, `mupdf.merge+qpdf.linearize+open (fresh WASM) ${pages}p`, {
                    work: () => Effect.runPromise(mergeAndLinearize(bytes).pipe(Effect.flatMap(describeOutput))),
                    validate: ({ bytes: output, pageCount, intact }) => {
                        assert.deepStrictEqual({ pageCount, intact }, { pageCount: pages * 2, intact: true });
                        assert.match(new TextDecoder().decode(output.subarray(0, 1024)), /\/Linearized\s+1\b/u);
                    },
                    fingerprint: ({ pageCount, intact }) => [pageCount, intact],
                }),
            ],
            check: BenchmarkCase.async(bench, `qpdf.check (fresh WASM) ${pages * 2}p`, {
                work: () =>
                    Effect.runPromise(
                        Effect.gen(function* () {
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
                            qpdf.FS.writeFile('document.pdf', linearized);
                            return qpdf.callMain(['document.pdf', '--check']);
                        }),
                    ),
                validate: (status) => assert.strictEqual(status, 0),
            }),
        }));
        await Oracle.scale(bench, Array.map(registrations, Struct.get('scaled')));
        await bench.compare(...Array.map(registrations, Struct.get('check')));
    });

    it('PAdES B-B signature preparation and signing', async ({ bench, random }) => {
        const identity = await Effect.runPromise(
            Effect.gen(function* () {
                const keys = yield* Effect.promise(() => crypto.subtle.generateKey({ name: 'RSASSA-PKCS1-v1_5', modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' }, true, ['sign', 'verify']));
                const name = new RelativeDistinguishedNames({ typesAndValues: [new AttributeTypeAndValue({ type: '2.5.4.3', value: new Utf8String({ value: 'Rasm Benchmark Signer' }) })] });
                const certificate = new Certificate({
                    version: 2,
                    serialNumber: new Integer({ value: 1 }),
                    issuer: name,
                    subject: name,
                    notBefore: new Time({ value: DateTime.toDateUtc(DateTime.makeUnsafe('2020-01-01T00:00:00Z')) }),
                    notAfter: new Time({ value: DateTime.toDateUtc(DateTime.makeUnsafe('2040-01-01T00:00:00Z')) }),
                });
                yield* Effect.promise(() => certificate.subjectPublicKeyInfo.importKey(keys.publicKey));
                yield* Effect.promise(() => certificate.sign(keys.privateKey, 'SHA-256'));
                const der = new Uint8Array(certificate.toSchema().toBER());
                return { der, signer: new CryptoKeySigner(keys.privateKey, der, 'RSA', 'RSASSA-PKCS1-v1_5') };
            }),
        );
        const sign = (bytes: Uint8Array) => Signatures.sign(bytes, { signer: identity.signer, fieldName: 'Approval', level: 'B-B', signingTime: SIGNING_TIME });
        const fixtures = await Effect.runPromise(
            Effect.forEach(
                PAGE_COUNTS,
                Effect.fnUntraced(function* (pages: number) {
                    const { bytes } = yield* buildSpecPdf(pages, random);
                    const signed = yield* sign(bytes);
                    const fields = yield* Signatures.list(signed);
                    const report = yield* Signatures.verify(signed, { anchors: [identity.der] });
                    assert.strictEqual(fields.length, 1);
                    assert.isTrue(fields.some((field) => Signatures.Field.guards.Signed(field) && field.field === 'Approval' && field.subFilter === 'ETSI.CAdES.detached' && field.byteRange[0] === 0 && field.byteRange[2] + field.byteRange[3] === signed.length));
                    assert.isTrue(Signatures.History.guards.Valid(report.history));
                    assert.strictEqual(report.signatures.length, 1);
                    assert.isTrue(report.signatures.every(({ intact, chain }) => intact && chain === 'Trusted'));
                    return { pages, bytes };
                }),
            ),
        );
        const registrations = Array.map(fixtures, ({ bytes, pages }) => [
            BenchmarkCase.async(bench, `libpdf.pades-b-b+open ${pages}p`, {
                work: () => Effect.runPromise(sign(bytes).pipe(Effect.flatMap(describeOutput))),
                validate: ({ pageCount, intact }) => assert.deepStrictEqual({ pageCount, intact }, { pageCount: pages, intact: true }),
                fingerprint: ({ pageCount, intact }) => [pageCount, intact],
            }),
        ]);
        await Oracle.scale(bench, registrations);
    });

    it('PDF/A-2b conversion and validation: fresh Kura instance vs cached service', async ({ bench, random }) => {
        const fixtures = await Effect.runPromise(Effect.forEach(Array.make(2, 12), (pages) => buildSpecPdf(pages, random)));
        const runtime = ManagedRuntime.make(Kura.layerWasm);
        onTestFinished(() => runtime.dispose());

        const regimes = {
            'fresh-instance': (bytes: Uint8Array) => Effect.runPromise(archive(bytes).pipe(Effect.provide(Kura.layerWasm))),
            warm: (bytes: Uint8Array) => runtime.runPromise(archive(bytes)),
        };
        const registrations = Array.map(fixtures, ({ bytes, pages }) =>
            Record.map(regimes, (run, regime) =>
                BenchmarkCase.async(bench, `kura.pdfa2b ${regime} ${pages}p`, {
                    work: () => run(bytes).then(({ bytes: converted, compliant, findings }) => Effect.runPromise(describeOutput(converted).pipe(Effect.map((output) => ({ ...output, compliant, findings: findings.length }))))),
                    validate: ({ pageCount, intact, compliant }) => assert.deepStrictEqual({ pageCount, intact, compliant }, { pageCount: pages, intact: true, compliant: true }),
                    fingerprint: ({ pageCount, intact, compliant, findings }) => [[pageCount, intact], compliant, findings],
                }),
            ),
        );
        await bench.compare(...Array.map(registrations, Struct.get('fresh-instance')));
        await Oracle.scale(
            bench,
            Array.map(registrations, ({ warm }) => [warm]),
        );
    });
});
