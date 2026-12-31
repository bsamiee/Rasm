import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, describe, it, layer } from '@effect/vitest';
import { PDF, PdfArray, PdfName, type PDFPage, PdfStream, rgb } from '@libpdf/core';
import { ConformanceEngine } from '@rasm/pdf/conformance/engine';
import { NodeConformanceEngine } from '@rasm/pdf/conformance/engine.node';
import { ConformanceReport } from '@rasm/pdf/conformance/report';
import { PdfDocument } from '@rasm/pdf/document';
import { Array, Effect, Layer, Option, Order, Struct } from 'effect';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [FIXTURES] ------------------------------------------------------------------------

const plain = samplePdf({ lines: ['Body'] });

const archive = Effect.map(
    Effect.flatMap(plain, (document) => ConformanceReport.convert(document, '2b')),
    Struct.get('document'),
);

// --- [TESTS] ---------------------------------------------------------------------------

describe.each([
    { engine: 'WebAssembly', provided: Layer.empty },
    { engine: 'native', provided: Layer.provide(NodeConformanceEngine, nodeServices) },
])('conformance on the $engine engine', ({ provided }) => {
    layer(provided)((suite) => {
        suite.effect(
            'converts a page into an archive both validators accept',
            Effect.fnUntraced(function* () {
                const converted = yield* archive;
                yield* readWithQpdf(yield* converted.bytes);
                const [before, after] = yield* Effect.all([Effect.flatMap(plain, (document) => ConformanceReport.validate(document, '2b')), ConformanceReport.validate(converted, '2b')]);
                assert.deepStrictEqual([before.compliant, new Set(before.findings.map(Struct.get('source'))), { ...after }], [false, new Set(['kura', 'page-validation']), { compliant: true, findings: [] }]);
            }),
        );

        suite.effect(
            'converts colors of the chosen objects alone',
            Effect.fnUntraced(function* () {
                const document = yield* samplePdf({ draw: (page) => page.drawRectangle({ x: 0, y: 0, width: 50, height: 50, color: rgb(1, 0, 0) }) });
                const converted = yield* Effect.forEach([['text', 'vector'], ['images']] as const, (convertObjects) => Effect.map(ConformanceReport.convert(document, '2b', { convertColors: 'gray', convertObjects: [...convertObjects] }), ({ findings }) => findings.some(({ code }) => code === 'COLOR_CONVERTED')));
                assert.deepStrictEqual(converted, [true, false]);
            }),
        );

        suite.effect(
            'reads a locked file by the password that opened it, and names the standard a file could meet instead',
            Effect.fnUntraced(function* () {
                const bytes = yield* (yield* samplePdf({})).save({ protection: { userPassword: 'user', ownerPassword: 'owner' } });
                const locked = yield* PdfDocument.open(bytes, { password: 'user' });
                const { compliant } = yield* ConformanceReport.validate(locked, '2b');
                const { reason, message } = yield* Effect.flip(ConformanceReport.convert(yield* samplePdf({}), 'x4p'));
                assert.deepStrictEqual([compliant, reason], [false, { _tag: 'Nonconforming', engine: 'kura', suggested: 'x4' }]);
                assert.include(message, 'PDF/X-4');
            }),
        );

        suite.effect(
            'reports the pages a preflight profile hits, with its variables and beside document findings',
            Effect.fnUntraced(function* () {
                const document = yield* samplePdf(...[4, 12, 8].map((size) => ({ draw: (page: PDFPage) => page.drawText('Text', { x: 72, y: 72, size }) })));
                const profile = {
                    'kura-profile': 1,
                    variables: [{ name: 'least', type: 'text', default: '5pt' }],
                    checks: [
                        { name: 'Small text', severity: 'Error', all: [{ check: 'text.size', op: '<', value: '{least}' }] },
                        { name: 'Few pages', severity: 'Warn', all: [{ check: 'document.page_count', op: '<', value: 9 }] },
                    ],
                } as const;
                const reports = yield* Effect.forEach([{}, { pages: [1] }, { pages: [2], variables: { least: '10pt' } }], (options) => ConformanceReport.preflight(document, profile, options));
                assert.deepStrictEqual(
                    reports.map(({ compliant, counts, findings }) => [compliant, counts, findings.filter(({ code }) => code === 'CHECK_HIT').map(Struct.get('pages'))]),
                    [
                        [false, { Info: 0, Warn: 1, Error: 1 }, [[0], []]],
                        [true, { Info: 0, Warn: 1, Error: 0 }, [[]]],
                        [false, { Info: 1, Warn: 1, Error: 1 }, [[0, 2], []]],
                    ],
                );
            }),
        );
    });
});

describe('validation', () => {
    it.effect(
        'reports a rule broken on a page with the clause it breaks and the index of that page',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({}, {});
            yield* document.use('font', (pdf) => {
                pdf.findPage(1).put('Resources', { Font: { F0: pdf.addObject({ Type: 'Font', Subtype: 'Type1', BaseFont: 'Helvetica' }) } });
                pdf.findPage(1).put('Contents', pdf.addStream('BT /F0 12 Tf (Body) Tj ET', {}));
            });
            const { findings } = yield* ConformanceReport.validate(document, '2b');
            assert.deepStrictEqual(
                findings.flatMap(({ code, severity, pages, clause, source }) => (code === 'ISO 19005-2:2011:6.2.11.4.1:1' ? [{ severity, pages, clause, source }] : [])),
                [{ severity: 'Error', pages: [1], clause: Option.some('6.2.11.4.1'), source: 'page-validation' }],
            );
        }),
    );

    it.effect.each([
        { refusing: 'the conformance engine', standard: '2b', compliant: false, file: archive },
        { refusing: 'the page validator', standard: '2b', compliant: true, file: plain },
        { refusing: 'the structural check', standard: 'x4', compliant: true, file: plain },
    ] as const)(
        'finds a file not compliant when $refusing alone refuses it',
        Effect.fnUntraced(function* ({ standard, compliant, file }) {
            const report = yield* ConformanceReport.validate(yield* file, standard).pipe(Effect.provideService(ConformanceEngine, () => Effect.succeed({ ok: true, compliant })));
            assert.isFalse(report.compliant);
        }),
    );

    it.effect.each([
        { name: 'counting the carriage return that ends its data', declared: 4, expected: { compliant: true, findings: [] } },
        { name: 'two bytes short of its data', declared: 2, expected: { compliant: false, findings: ['kura FILE_STRUCTURE_NONCONFORMING', 'page-validation ISO 19005-2:2011:6.1.7.1:1'] } },
    ])(
        'judges a stream Length $name',
        Effect.fnUntraced(function* ({ declared, expected }) {
            const archived = yield* Effect.flatMap(archive, (document) => document.bytes);
            const pdf = yield* Effect.promise(() => PDF.load(archived));
            const page = yield* Effect.fromNullishOr(pdf.getPage(0));
            const stream = new PdfStream([], new TextEncoder().encode('q Q\r'));
            page.dict.set(PdfName.Contents, PdfArray.of(...Array.fromNullishOr(page.dict.get(PdfName.Contents)), pdf.context.register(stream)));
            const saved = yield* Effect.promise(() => pdf.save({ incremental: true, compressStreams: false }));
            const length = new TextDecoder('latin1').decode(saved).indexOf('>>\nstream\nq Q\r\nendstream') - 1;
            const judged = yield* PdfDocument.open(saved.with(length, String(declared).charCodeAt(0)));
            const { compliant, findings } = yield* ConformanceReport.validate(judged, '2b');
            assert.deepStrictEqual(
                {
                    compliant,
                    findings: Array.sort(
                        findings.map(({ source, code }) => `${source} ${code}`),
                        Order.String,
                    ),
                },
                expected,
            );
        }),
    );

    it.effect(
        'judges a standard the conformance engine does not know by the other validators, and refuses one that none knows',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const { compliant, findings } = yield* ConformanceReport.validate(document, 'ua1');
            const { reason } = yield* Effect.flip(ConformanceReport.validate(document, 'ua2'));
            assert.deepStrictEqual([compliant, new Set(findings.map(Struct.get('source'))), reason], [false, new Set(['page-validation', 'pdfnative']), { _tag: 'Unsupported', engine: 'kura' }]);
        }),
    );

    it.effect(
        'judges a locked file by every check an open one gets, and names its lock where the standard forbids one',
        Effect.fnUntraced(function* () {
            const lock = Effect.fnUntraced(function* (document: PdfDocument) {
                return yield* PdfDocument.open(yield* document.save({ protection: { userPassword: 'user', ownerPassword: 'owner' } }), { password: 'user' });
            });
            const open = yield* plain;
            const locked = yield* lock(open);
            const judged = yield* Effect.forEach([open, locked], (document) =>
                Effect.forEach(['2b', 'ua1', 'x4'] as const, (standard) => Effect.map(ConformanceReport.validate(document, standard), ({ findings }) => findings.filter(({ source }) => source !== 'kura').map(Struct.pick(['source', 'code', 'detail', 'pages'])))),
            );
            const [expected = [], lockedFindings = []] = judged;
            const { compliant, findings } = yield* ConformanceReport.validate(yield* Effect.flatMap(archive, lock), '2b');
            assert.deepStrictEqual(lockedFindings, expected);
            assert.deepStrictEqual([expected.every(Array.isReadonlyArrayNonEmpty), compliant, new Set(findings.map(Struct.get('source')))], [true, false, new Set(['kura'])]);
        }),
    );

    it.effect(
        'refuses a file over the limits it is given',
        Effect.fnUntraced(function* () {
            const { reason } = yield* Effect.flip(ConformanceReport.validate(yield* samplePdf({}, {}), '2b', { limits: { maxObjectCount: 3 } }));
            assert.deepStrictEqual(reason, { _tag: 'Unsupported', engine: 'page-validation' });
        }),
    );
});

describe('engine faults', () => {
    it.effect(
        'keeps the exit code of a native run that ends without a report',
        Effect.fnUntraced(
            function* () {
                const { reason } = yield* Effect.flip(ConformanceReport.convert(yield* samplePdf({}), '2b', { inkLimit: 99 }));
                assert.deepStrictEqual(reason, { _tag: 'Failed', engine: 'kura', code: 64 });
            },
            Effect.provide(Layer.provide(NodeConformanceEngine, nodeServices)),
        ),
    );

    it.effect(
        'refuses options the WebAssembly engine would ignore',
        Effect.fnUntraced(function* () {
            const { reason } = yield* Effect.flip(ConformanceReport.convert(yield* samplePdf({}), '2b', { native: { ocr: true } }));
            assert.deepStrictEqual(reason, { _tag: 'Unsupported', engine: 'kura' });
        }),
    );

    it.effect.each([
        { name: 'no level outside the standards', rejection: { errorCode: 'TRANSPARENCY_P1', suggestedLevel: 'none' }, expected: { _tag: 'Nonconforming', engine: 'kura' } },
        { name: 'an engine fault for a code it does not know', rejection: { errorCode: 'UNLISTED' }, expected: { _tag: 'Failed', engine: 'kura' } },
    ])(
        'reports $name',
        Effect.fnUntraced(function* ({ rejection, expected }) {
            const { reason } = yield* Effect.flip(ConformanceReport.convert(yield* samplePdf({}), '1b')).pipe(Effect.provideService(ConformanceEngine, () => Effect.succeed({ ok: false, error: 'rejected', ...rejection })));
            assert.deepStrictEqual<unknown>(reason, expected);
        }),
    );
});
