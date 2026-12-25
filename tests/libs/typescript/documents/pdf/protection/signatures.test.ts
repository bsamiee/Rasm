import { assert, describe, it } from '@effect/vitest';
import { CryptoKeySigner, SignatureError } from '@libpdf/core';
import { Assembly } from '@rasm/pdf/assembly';
import { Document } from '@rasm/pdf/document';
import { Forms } from '@rasm/pdf/interactive/forms';
import { Signatures } from '@rasm/pdf/protection/signatures';
import { Bytes, DateTime, Effect } from 'effect';
import { BasicConstraints, Certificate, Extension, id_BasicConstraints, RelativeDistinguishedNames } from 'pkijs';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [FIXTURES] ------------------------------------------------------------------------

const der = (tag: number, ...content: readonly Uint8Array[]): Uint8Array<ArrayBuffer> => {
    const body = Bytes.concat(content);
    return Bytes.concat([Uint8Array.of(tag, body.length), body]);
};

const commonName = (name: string) => RelativeDistinguishedNames.fromBER(der(0x30, der(0x31, der(0x30, Uint8Array.of(0x06, 0x03, 0x55, 0x04, 0x03), der(0x0c, new TextEncoder().encode(name))))));

const signers = Effect.promise(async () => {
    const [authority, leaf] = await Promise.all([crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']), crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify'])]);
    const issue = async (serial: number, subject: string, publicKey: CryptoKey) => {
        const certificate = new Certificate();
        certificate.version = 2;
        certificate.serialNumber.valueBlock.valueHexView = Uint8Array.of(serial);
        certificate.subject = commonName(subject);
        certificate.issuer = commonName('Root');
        certificate.notBefore.value = DateTime.toDateUtc(DateTime.makeUnsafe('2020-01-01'));
        certificate.notAfter.value = DateTime.toDateUtc(DateTime.makeUnsafe('2049-01-01'));
        certificate.extensions = [new Extension({ extnID: id_BasicConstraints, critical: true, extnValue: new BasicConstraints({ cA: subject === 'Root' }).toSchema().toBER() })];
        await certificate.subjectPublicKeyInfo.importKey(publicKey);
        await certificate.sign(authority.privateKey, 'SHA-256');
        return new Uint8Array(certificate.toSchema().toBER());
    };
    const [root, certificate] = await Promise.all([issue(1, 'Root', authority.publicKey), issue(2, 'Alice, Signer', leaf.publicKey)]);
    return { root, chained: new CryptoKeySigner(leaf.privateKey, certificate, 'EC', 'ECDSA', [root]), alone: new CryptoKeySigner(leaf.privateKey, certificate, 'EC', 'ECDSA') };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('document signatures', () => {
    it.effect(
        'certifies a document and reports a later change as a violation',
        Effect.fnUntraced(function* () {
            const { root, chained } = yield* signers;
            const certified = yield* Signatures.sign(yield* samplePdf({}), { signer: chained, fieldName: 'Certified', certification: { permissions: 1 } });
            const read = yield* qpdf(certified);
            const reference = ['trailer', '/Root', '/Perms', '/DocMDP', '/Reference', 0] as const;
            assert.deepStrictEqual([read(...reference, '/TransformMethod'), read(...reference, '/TransformParams', '/P'), read(...reference, '/TransformParams', '/V')], ['/DocMDP', 1, '/1.2']);
            const document = yield* Document.open(certified);
            yield* Assembly.rotate(document, [0], 90);
            const changed = yield* Document.save(document, Document.WriteOptions.cases.Incremental.make({}));
            const histories = yield* Effect.forEach([certified, changed], (bytes) => Effect.map(Signatures.verify(bytes, { anchors: [root] }), ({ history }) => history));
            assert.deepStrictEqual(histories, [Signatures.History.cases.Valid.make({}), Signatures.History.cases.Violated.make({ revision: 3 })]);
        }),
    );

    it.effect(
        'stays intact through one edit after another of a document saved with no mode named',
        Effect.fnUntraced(function* () {
            const { root, chained } = yield* signers;
            const signed = yield* Signatures.sign(yield* samplePdf({}, {}, {}), { signer: chained, fieldName: 'Approval' });
            const document = yield* Document.open(signed);
            const outcomes = yield* Effect.forEach(
                [0, 1, 2],
                Effect.fnUntraced(function* (page) {
                    yield* Assembly.rotate(document, [page], 90);
                    const bytes = yield* Document.save(document);
                    const read = yield* qpdf(bytes);
                    const { signatures } = yield* Signatures.verify(bytes, { anchors: [root] });
                    return [Bytes.Equivalence(bytes.subarray(0, signed.length), signed), signatures.map(({ intact }) => intact), [0, 1, 2].map((index) => read('pages', index, 'object', '/Rotate') ?? 0)];
                }),
            );
            assert.deepStrictEqual(outcomes, [
                [true, [true], [90, 0, 0]],
                [true, [true], [90, 90, 0]],
                [true, [true], [90, 90, 90]],
            ]);
        }),
    );

    it.effect(
        'refuses to certify a document that is already signed',
        Effect.fnUntraced(function* () {
            const { chained } = yield* signers;
            const signed = yield* Signatures.sign(yield* samplePdf({}), { signer: chained, fieldName: 'Approval' });
            const error = yield* Signatures.sign(signed, { signer: chained, fieldName: 'Late', certification: { permissions: 1 } }).pipe(Effect.flip);
            assert.instanceOf(error.cause, SignatureError);
            assert.strictEqual(error.cause.code, 'CERTIFICATION_NOT_FIRST');
        }),
    );

    it.effect(
        'judges a chain by its anchors and the certificates it carries',
        Effect.fnUntraced(function* () {
            const { root, chained, alone } = yield* signers;
            const chains = yield* Effect.forEach(
                [
                    { signer: chained, anchors: [root] },
                    { signer: chained, anchors: [] },
                    { signer: alone, anchors: [root] },
                    { signer: alone, anchors: [] },
                ],
                Effect.fnUntraced(function* ({ signer, anchors }) {
                    const { signatures } = yield* Signatures.verify(yield* Signatures.sign(yield* samplePdf({}), { signer, fieldName: 'Approval' }), { anchors });
                    return signatures.map(({ intact, chain }) => ({ intact, chain }));
                }),
            );
            assert.deepStrictEqual(
                chains.flat(),
                (['Trusted', 'Untrusted', 'Trusted', 'Incomplete'] as const).map((chain) => ({ intact: true, chain })),
            );
        }),
    );

    it.effect(
        'finds a changed byte and names the signer as RFC 4514 escapes it',
        Effect.fnUntraced(function* () {
            const { root, chained } = yield* signers;
            const signed = yield* Signatures.sign(yield* samplePdf({}), { signer: chained, fieldName: 'Approval' });
            const { signatures } = yield* Signatures.verify(
                signed.map((byte, offset) => (offset === 10 ? byte ^ 1 : byte)),
                { anchors: [root] },
            );
            assert.deepStrictEqual(
                signatures.map(({ intact, signer }) => [intact, signer]),
                [[false, String.raw`CN=Alice\, Signer`]],
            );
        }),
    );

    it.effect(
        'tells validation data, a change, and another signature apart after a signature',
        Effect.fnUntraced(function* () {
            const { root, chained } = yield* signers;
            const signed = yield* Signatures.sign(yield* samplePdf({}), { signer: chained, fieldName: 'First' });
            const stored = yield* Document.open(signed);
            stored
                .getTrailer()
                .get('Root')
                .put('DSS', stored.addObject({ Type: 'DSS', Certs: [stored.addStream(root, {})] }));
            const extended = yield* Document.save(stored, Document.WriteOptions.cases.Incremental.make({}));
            const turned = yield* Document.open(extended);
            yield* Assembly.rotate(turned, [0], 90);
            const changed = yield* Document.save(turned, Document.WriteOptions.cases.Incremental.make({}));
            const countersigned = yield* Signatures.sign(changed, { signer: chained, fieldName: 'Second' });
            const { signatures } = yield* Signatures.verify(countersigned, { anchors: [root] });
            assert.deepStrictEqual(
                signatures.map(({ field, revision, later }) => ({ field, revision, later })),
                [
                    { field: 'First', revision: { signed: 2, total: 5 }, later: ['ValidationData', 'Modification', 'Signature'] },
                    { field: 'Second', revision: { signed: 5, total: 5 }, later: [] },
                ],
            );
            assert.deepStrictEqual(yield* Signatures.revision(countersigned, 'First'), signed);
        }),
    );

    it.effect(
        'lists an unsigned field that holds itself once and finds no revision it signed',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* Forms.create(yield* samplePdf({}), [Forms.FieldSpec.Signature({ name: 'Blank' })]));
            const field = document.getTrailer().get('Root', 'AcroForm', 'Fields', 0);
            field.put('Kids', [field]);
            const bytes = yield* Document.save(document);
            assert.deepStrictEqual(yield* Signatures.list(bytes), [Signatures.Field.cases.Unsigned.make({ field: 'Blank' })]);
            const refusals = yield* Effect.forEach(['Blank', 'Absent'], (name) => Effect.flip(Signatures.revision(bytes, name)));
            assert.deepStrictEqual(
                refusals.map(({ _tag }) => _tag),
                ['NoSuchElementError', 'NoSuchElementError'],
            );
        }),
    );

    it.effect(
        'calls an anchor that holds no certificate malformed',
        Effect.fnUntraced(function* () {
            const { reason, subject } = yield* Signatures.verify(yield* samplePdf({}), { anchors: [new Uint8Array([0, 1])] }).pipe(Effect.flip);
            assert.deepStrictEqual([reason, subject], [{ _tag: 'Malformed' }, 'trust anchor']);
        }),
    );
});
