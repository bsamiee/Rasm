import { CryptoKeySigner } from '@libpdf/core';
import { Assembly } from '@rasm/pdf/assembly';
import { Kura } from '@rasm/pdf/conformance/kura';
import { Validation } from '@rasm/pdf/conformance/validation';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { Imposition } from '@rasm/pdf/prepress/imposition';
import { Signatures } from '@rasm/pdf/protection/signatures';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Integer, Utf8String } from 'asn1js';
import { Array, DateTime, Effect, Option, Stream } from 'effect';
import { AttributeTypeAndValue, Certificate, RelativeDistinguishedNames, Time } from 'pkijs';
import { assert, describe, it } from 'vitest';
import { SpecSheets } from '#/spec-sheets';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(1, 50);

// --- [OPERATIONS] ----------------------------------------------------------------------

const impose = (bytes: Uint8Array) =>
    Imposition.impose(bytes, {
        sheet: { width: 1200, height: 860 },
        spacing: Imposition.Spacing.make({ bleed: 0, gutter: 0, margin: 0 }),
        scheme: Imposition.Scheme.cases.Booklet.make({ creep: 0.1 }),
    });

const describeOutput = (bytes: Uint8Array) =>
    Document.open(bytes).pipe(
        Effect.map((document) => document.countPages()),
        Effect.scoped,
        Effect.map((pageCount) => ({ bytes, pageCount, intact: /startxref\s+\d+\s+%%EOF\s*$/u.test(new TextDecoder().decode(bytes.subarray(-512))) })),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/pdf', () => {
    it('booklet imposition and merged linearized assembly', async ({ bench, random }) => {
        const rows = await Effect.runPromise(
            Effect.contextWith((context) =>
                Effect.forEach(
                    Array.make(8, 64),
                    Effect.fnUntraced(function* (pages: number) {
                        const run = Effect.runPromiseWith(context);
                        const { bytes, text } = yield* SpecSheets.build(pages, random);
                        const imposed = yield* impose(bytes).pipe(
                            Effect.flatMap((output) => Document.open(output)),
                            Effect.flatMap((document) =>
                                Text.pages(document).pipe(
                                    Stream.map(({ layout }) => layout.text()),
                                    Stream.runCollect,
                                ),
                            ),
                            Effect.scoped,
                        );
                        assert.strictEqual(SpecSheets.digest(imposed), SpecSheets.digest(text));
                        return [
                            BenchmarkCase.async(bench, `imposition.impose+open ${pages} pages`, {
                                work: () => run(impose(bytes).pipe(Effect.flatMap(describeOutput))),
                                validate: ({ pageCount, intact }) => assert.deepStrictEqual({ pageCount, intact }, { pageCount: 2 * Math.ceil(pages / 4), intact: true }),
                                fingerprint: ({ pageCount, intact }) => [pageCount, intact],
                            }),
                            BenchmarkCase.async(bench, `assembly.merge+linearize+open ${pages} pages`, {
                                work: () => run(Assembly.merge([Assembly.Source.make({ bytes }), Assembly.Source.make({ bytes })], Document.WriteOptions.cases.Full.make({ linearize: true })).pipe(Effect.flatMap(describeOutput))),
                                validate: ({ bytes: output, pageCount, intact }) => {
                                    assert.deepStrictEqual({ pageCount, intact }, { pageCount: pages * 2, intact: true });
                                    assert.match(new TextDecoder().decode(output.subarray(0, 1024)), /\/Linearized\s+1\b/u);
                                },
                                fingerprint: ({ pageCount, intact }) => [pageCount, intact],
                            }),
                        ];
                    }),
                ),
            ),
        );
        await Oracle.scale(bench, rows);
    });

    it('PAdES B-B signing', async ({ bench, random }) => {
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
        const sign = (bytes: Uint8Array) => Signatures.sign(bytes, { signer: identity.signer, fieldName: 'Approval', level: 'B-B', signingTime: DateTime.toDateUtc(DateTime.makeUnsafe('2025-01-01T00:00:00Z')) });
        const rows = await Effect.runPromise(
            Effect.contextWith((context) =>
                Effect.forEach(
                    SIZES,
                    Effect.fnUntraced(function* (pages: number) {
                        const run = Effect.runPromiseWith(context);
                        const { bytes } = yield* SpecSheets.build(pages, random);
                        const signed = yield* sign(bytes);
                        const fields = yield* Signatures.list(signed);
                        const report = yield* Signatures.verify(signed, { anchors: [identity.der] });
                        assert.strictEqual(fields.length, 1);
                        assert.isTrue(fields.some((field) => Signatures.Field.guards.Signed(field) && field.field === 'Approval' && field.subFilter === 'ETSI.CAdES.detached' && field.byteRange[0] === 0 && field.byteRange[2] + field.byteRange[3] === signed.length));
                        assert.isTrue(Signatures.History.guards.Valid(report.history));
                        assert.strictEqual(report.signatures.length, 1);
                        assert.isTrue(report.signatures.every(({ intact, chain }) => intact && chain === 'Trusted'));
                        return [
                            BenchmarkCase.async(bench, `signatures.sign+open ${pages} pages`, {
                                work: () => run(sign(bytes).pipe(Effect.flatMap(describeOutput))),
                                validate: ({ pageCount, intact }) => assert.deepStrictEqual({ pageCount, intact }, { pageCount: pages, intact: true }),
                                fingerprint: ({ pageCount, intact }) => [pageCount, intact],
                            }),
                        ];
                    }),
                ),
            ),
        );
        await Oracle.scale(bench, rows);
    });

    it('PDF/A-2b conversion through the warm Kura engine', ({ bench, random }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(Kura.context(yield* Kura.make()));
            const rows = yield* Effect.forEach(SIZES, (pages) =>
                Effect.map(SpecSheets.build(pages, random), ({ bytes }) => [
                    BenchmarkCase.async(bench, `kura.convert+open ${pages} pages`, {
                        work: () => run(Kura.use((kura) => kura.convert(bytes, Option.some('2b'))).pipe(Effect.flatMap(({ pdf }) => describeOutput(pdf)))),
                        validate: ({ pageCount, intact }) => assert.deepStrictEqual({ pageCount, intact }, { pageCount: pages, intact: true }),
                        fingerprint: ({ pageCount, intact }) => [pageCount, intact],
                    }),
                ]),
            );
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise));

    it('PDF/A-2b validation of converted documents', ({ bench, random }) =>
        Effect.gen(function* () {
            const context = Kura.context(yield* Kura.make());
            const run = Effect.runPromiseWith(context);
            const rows = yield* Effect.forEach(Array.make(16, 128), (pages) =>
                SpecSheets.build(pages, random).pipe(
                    Effect.flatMap(({ bytes }) => Kura.use((kura) => kura.convert(bytes, Option.some('2b')))),
                    Effect.map(({ pdf }) => [
                        BenchmarkCase.async(bench, `validation.validate pdfa-2b ${pages} pages`, {
                            work: () => run(Validation.validate(pdf, '2b')),
                            validate: ({ compliant }) => assert.isTrue(compliant),
                            fingerprint: ({ compliant, findings }) => [compliant, findings.length],
                        }),
                    ]),
                ),
            ).pipe(Effect.provideContext(context));
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise));
});
