import { CryptoKeySigner } from '@libpdf/core';
import { Workload } from '@rasm/bench/workload';
import { Assembly } from '@rasm/pdf/assembly';
import { Kura } from '@rasm/pdf/conformance/kura';
import { Validation } from '@rasm/pdf/conformance/validation';
import { Document } from '@rasm/pdf/document';
import { Imposition } from '@rasm/pdf/prepress/imposition';
import { Signatures } from '@rasm/pdf/protection/signatures';
import { Integer, Utf8String } from 'asn1js';
import { Array, DateTime, Effect, identity, Option, Order } from 'effect';
import { AttributeTypeAndValue, Certificate, RelativeDistinguishedNames, Time } from 'pkijs';
import { assert, describe, it } from 'vitest';
import { specSheets } from '#/spec-sheets';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SECTION = /\bS(?<page>\d+)\.\d+/gv;
const BYTE_RANGE = /\/ByteRange\s*\[\s*0\s+\d+\s+(?<start>\d+)\s+(?<length>\d+)\s*\]/v;
const LATIN1 = new TextDecoder('latin1');
const SHEET = { width: 1200, height: 860 };

// --- [OPERATIONS] ----------------------------------------------------------------------

const sourcePages = (engine: Effect.Success<typeof Document.mupdf>, bytes: Uint8Array) => {
    const document = engine.PDFDocument.openDocument(bytes);
    return Array.makeBy(document.countPages(), (index) => Array.dedupe([...document.loadPage(index).toStructuredText('preserve-whitespace').asText().matchAll(SECTION)].map(({ groups }) => Number(groups?.['page']))).toSorted(Order.Number));
};

const unchanged = (pages: number) => Array.makeBy(pages, (index) => [index + 1]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/pdf', () => {
    it('booklet imposition and merged linearized assembly', { timeout: 900_000 }, ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context());
            const engine = yield* Document.mupdf;
            const inputs = yield* Effect.forEach([8, 256], (pages) => Effect.map(specSheets(pages), ({ bytes }) => [pages, { pages, bytes }] as const));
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
                        cost: identity,
                    }),
                    workload('Assembly.merge linearized pages', {
                        work: ({ bytes }) => run(Assembly.merge([Assembly.Source.make({ bytes }), Assembly.Source.make({ bytes })], Document.WriteOptions.cases.Full.make({ linearize: true }))),
                        verify: (output, { pages }) => {
                            assert.deepStrictEqual(sourcePages(engine, output), [...unchanged(pages), ...unchanged(pages)]);
                            assert.match(LATIN1.decode(output.subarray(0, 1024)), /\/Linearized\s+1\b/v);
                        },
                        digest: (output) => sourcePages(engine, output),
                        cost: identity,
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it('PAdES B-B signing and verification', { timeout: 900_000 }, ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context());
            const engine = yield* Document.mupdf;
            const keys = yield* Effect.promise(() => crypto.subtle.generateKey({ name: 'RSASSA-PKCS1-v1_5', modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' }, true, ['sign', 'verify']));
            const name = new RelativeDistinguishedNames({ typesAndValues: [new AttributeTypeAndValue({ type: '2.5.4.3', value: new Utf8String({ value: 'Approver' }) })] });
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
            const anchor = new Uint8Array(certificate.toSchema().toBER());
            const signer = new CryptoKeySigner(keys.privateKey, anchor, 'RSA', 'RSASSA-PKCS1-v1_5');
            const sign = (bytes: Uint8Array) => Signatures.sign(bytes, { signer, fieldName: 'Approval', level: 'B-B', signingTime: DateTime.toDateUtc(DateTime.makeUnsafe('2025-01-01T00:00:00Z')) });
            const inputs = yield* Effect.forEach([10, 500], (pages) => specSheets(pages).pipe(Effect.flatMap(({ bytes }) => Effect.map(sign(bytes), (signed) => [pages, { pages, bytes, signed }] as const))));
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('Signatures.sign pages', {
                        work: ({ bytes }) => run(sign(bytes)),
                        verify: (signed, { pages }) => {
                            const covered = BYTE_RANGE.exec(LATIN1.decode(signed))?.groups;
                            assert.strictEqual(Number(covered?.['start']) + Number(covered?.['length']), signed.length);
                            assert.deepStrictEqual(sourcePages(engine, signed), unchanged(pages));
                        },
                        digest: (signed) => sourcePages(engine, signed),
                        cost: identity,
                    }),
                    workload('Signatures.verify pages', {
                        work: ({ signed }) => run(Signatures.verify(signed, { anchors: [anchor] })),
                        verify: ({ history, signatures }) => {
                            assert.isTrue(Signatures.History.guards.Valid(history));
                            assert.deepStrictEqual(
                                signatures.map(({ intact, chain }) => [intact, chain]),
                                [[true, 'Trusted']],
                            );
                        },
                        digest: ({ signatures }) => signatures.map(({ intact, chain }) => [intact, chain]),
                        cost: identity,
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it('PDF/A-2b conversion and validation', { timeout: 900_000 }, ({ bench }) =>
        Effect.gen(function* () {
            const context = Kura.context(yield* Kura.make());
            const run = Effect.runPromiseWith(context);
            const engine = yield* Document.mupdf;
            const convert = (bytes: Uint8Array) => Kura.use((kura) => kura.convert(bytes, Option.some('2b'))).pipe(Effect.map(({ pdf }) => pdf));
            const inputs = yield* Effect.forEach([8, 256], (pages) => specSheets(pages).pipe(Effect.flatMap(({ bytes }) => Effect.map(convert(bytes), (archived) => [pages, { pages, bytes, archived }] as const)))).pipe(Effect.provideContext(context));
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('kura.convert pages', {
                        work: ({ bytes }) => run(convert(bytes)),
                        verify: (archived, { pages }) => {
                            assert.deepStrictEqual(sourcePages(engine, archived), unchanged(pages));
                            assert.match(engine.PDFDocument.openDocument(archived).asPDF()?.getTrailer().get('Root', 'Metadata').readStream().asString() ?? '', /pdfaid:part(?:>|=["'])2/v);
                        },
                        digest: (archived) => sourcePages(engine, archived),
                        cost: identity,
                    }),
                    workload('Validation.validate pages', { work: ({ archived }) => run(Validation.validate(archived, '2b')), verify: ({ compliant }) => assert.isTrue(compliant), digest: ({ findings }) => findings.length, cost: identity }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );
});
