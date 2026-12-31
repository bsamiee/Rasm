import type { webcrypto } from 'node:crypto';
import { assert, describe, it } from '@effect/vitest';
import { CryptoKeySigner, SignatureError } from '@libpdf/core';
import { PdfDocument } from '@rasm/pdf/document';
import { FormField } from '@rasm/pdf/interactive/form-field';
import { Signature } from '@rasm/pdf/protection/signature';
import { Box } from '@rasm/vector/primitives/box';
import { Bytes, DateTime, Effect, Option, Struct } from 'effect';
import { BasicConstraints, Certificate, CertificateRevocationList, ContentInfo, EncapsulatedContentInfo, Extension, id_BasicConstraints, IssuerAndSerialNumber, RelativeDistinguishedNames, RevokedCertificate, SignedData, SignerInfo, Time } from 'pkijs';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const certifications = (fields: readonly (typeof Signature.Type)[]) => fields.map((field) => ('certification' in field ? field.certification : undefined));

const reopened = (document: PdfDocument) => Effect.flatMap(document.bytes, (bytes) => PdfDocument.open(bytes));

const rotatePage = (document: PdfDocument) =>
    document.page(0).pipe(
        Effect.flatMap((page) => page.rotate(90)),
        Effect.scoped,
    );

const storeCertificate = (document: PdfDocument, certificate: Uint8Array) =>
    document.use('security store', (pdf) => {
        pdf.getTrailer()
            .get('Root')
            .put('DSS', pdf.addObject({ Type: 'DSS', Certs: [pdf.addStream(certificate, {})] }));
    });

// --- [FIXTURES] ------------------------------------------------------------------------

const der = (tag: number, ...content: readonly Uint8Array[]): Uint8Array<ArrayBuffer> => {
    const body = Bytes.concat(content);
    return Bytes.concat([Uint8Array.of(tag), body.length < 0x80 ? Uint8Array.of(body.length) : Uint8Array.of(0x82, body.length >> 8, body.length), body]);
};

const commonName = (name: string) => RelativeDistinguishedNames.fromBER(der(0x30, der(0x31, der(0x30, Uint8Array.of(0x06, 0x03, 0x55, 0x04, 0x03), der(0x0c, new TextEncoder().encode(name))))));

const issued = async (issuer: webcrypto.CryptoKeyPair, serial: number, subject: string, { publicKey }: webcrypto.CryptoKeyPair, expires = '2049-01-01') => {
    const certificate = new Certificate();
    certificate.version = 2;
    certificate.serialNumber.valueBlock.valueHexView = Uint8Array.of(serial);
    certificate.subject = commonName(subject);
    certificate.issuer = commonName('Root');
    certificate.notBefore.value = DateTime.toDateUtc(DateTime.makeUnsafe('2020-01-01'));
    certificate.notAfter.value = DateTime.toDateUtc(DateTime.makeUnsafe(expires));
    certificate.extensions = [new Extension({ extnID: id_BasicConstraints, critical: true, extnValue: new BasicConstraints({ cA: subject === 'Root' }).toSchema().toBER() })];
    await certificate.subjectPublicKeyInfo.importKey(publicKey);
    await certificate.sign(issuer.privateKey, 'SHA-256');
    return new Uint8Array(certificate.toSchema().toBER());
};

const revoking = async ({ privateKey }: webcrypto.CryptoKeyPair, issuer: string, revoked: Uint8Array) => {
    const revokedAt = new Time({ value: DateTime.toDateUtc(DateTime.makeUnsafe('2026-01-01')) });
    const list = new CertificateRevocationList({
        version: 1,
        issuer: commonName(issuer),
        thisUpdate: revokedAt,
        nextUpdate: new Time({ value: DateTime.toDateUtc(DateTime.makeUnsafe('2049-01-01')) }),
        revokedCertificates: [new RevokedCertificate({ userCertificate: Certificate.fromBER(revoked).serialNumber, revocationDate: revokedAt })],
    });
    await list.sign(privateKey, 'SHA-256');
    return Uint8Array.fromHex(list.toString('hex'));
};

const stamped = async (digest: Uint8Array, certificate: Certificate, { privateKey }: webcrypto.CryptoKeyPair) => {
    const imprint = der(0x30, der(0x30, Uint8Array.of(0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01)), der(0x04, digest));
    const token = der(0x30, Uint8Array.of(0x02, 0x01, 0x01, 0x06, 0x02, 0x2a, 0x03), imprint, Uint8Array.of(0x02, 0x01, 0x01), der(0x18, new TextEncoder().encode('20200601120000Z')));
    const signed = new SignedData({
        version: 3,
        encapContentInfo: EncapsulatedContentInfo.fromBER(der(0x30, Uint8Array.of(0x06, 0x0b, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x10, 0x01, 0x04), der(0xa0, der(0x04, token)))),
        signerInfos: [new SignerInfo({ version: 1, sid: new IssuerAndSerialNumber({ issuer: certificate.issuer, serialNumber: certificate.serialNumber }) })],
        certificates: [certificate],
    });
    await signed.sign(privateKey, 0, 'SHA-256');
    return new Uint8Array(new ContentInfo({ contentType: ContentInfo.SIGNED_DATA, content: signed.toSchema(true) }).toSchema().toBER());
};

const signers = Effect.promise(async () => {
    const pair = () => crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']);
    const [authority, alice, mallory] = await Promise.all([pair(), pair(), pair()]);
    const [root, leaf, forged, expired] = await Promise.all([issued(authority, 1, 'Root', authority), issued(authority, 2, 'Alice, Signer', alice), issued(mallory, 2, 'Alice, Signer', mallory), issued(authority, 3, 'Alice, Signer', alice, '2021-01-01')]);
    const signer = ({ privateKey }: webcrypto.CryptoKeyPair, certificate: Uint8Array, chain?: Uint8Array[]) => new CryptoKeySigner(privateKey, certificate, 'EC', 'ECDSA', chain);
    const revocations = await Promise.all([revoking(authority, 'Root', leaf), revoking(authority, 'Root', expired), revoking(mallory, 'Elsewhere', leaf)]);
    return {
        root,
        leaf,
        revocations,
        chained: signer(alice, leaf, [root]),
        alone: signer(alice, leaf),
        forger: signer(mallory, forged),
        expired: signer(alice, expired),
        authority: { timestamp: (digest: Uint8Array) => stamped(digest, Certificate.fromBER(root), authority) },
        stranger: { timestamp: (digest: Uint8Array) => stamped(digest, Certificate.fromBER(forged), mallory) },
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('document signatures', () => {
    it.effect(
        'certifies a document and reports a later change as a violation',
        Effect.fnUntraced(function* () {
            const { root, chained } = yield* signers;
            const certified = yield* Signature.sign(yield* samplePdf({}), { signer: chained, fieldName: 'Certified', certification: { permissions: 1 } });
            const read = yield* readWithQpdf(yield* certified.bytes);
            const reference = ['trailer', '/Root', '/Perms', '/DocMDP', '/Reference', 0] as const;
            assert.deepStrictEqual([read(...reference, '/TransformMethod'), read(...reference, '/TransformParams', '/P'), read(...reference, '/TransformParams', '/V')], ['/DocMDP', 1, '/1.2']);
            assert.deepStrictEqual(certifications(yield* Signature.list(certified)), [Option.some(1 as const)]);
            const changed = yield* reopened(certified);
            yield* rotatePage(changed);
            const histories = yield* Effect.forEach([certified, changed], (document) => Effect.map(Signature.verify(document, { anchors: [root] }), ({ history }) => history));
            assert.deepStrictEqual(histories, [{ _tag: 'Valid' }, { _tag: 'Violated', revision: 3 }]);
        }),
    );

    it.effect(
        'reads a certification that states no permission as allowing form fields and signatures',
        Effect.fnUntraced(function* () {
            const { chained } = yield* signers;
            const certified = yield* Signature.sign(yield* samplePdf({}), { signer: chained, fieldName: 'Certified', certification: { permissions: 1 } });
            yield* certified.use('permission', (pdf) => {
                pdf.getTrailer().get('Root', 'Perms', 'DocMDP', 'Reference', 0, 'TransformParams').delete('P');
            });
            assert.deepStrictEqual(certifications(yield* Signature.list(certified)), [Option.some(2 as const)]);
        }),
    );

    it.effect(
        'stays intact through one edit after another of a document saved with no option',
        Effect.fnUntraced(function* () {
            const { root, chained } = yield* signers;
            const signed = yield* Signature.sign(yield* samplePdf({}, {}, {}), { signer: chained, fieldName: 'Approval' });
            const original = yield* signed.bytes;
            const outcomes = yield* Effect.forEach(
                [0, 1, 2],
                Effect.fnUntraced(function* (index) {
                    yield* Effect.scoped(Effect.flatMap(signed.page(index), (page) => page.rotate(90)));
                    const bytes = yield* signed.save();
                    const read = yield* readWithQpdf(bytes);
                    const { signatures } = yield* Effect.flatMap(PdfDocument.open(bytes), (saved) => Signature.verify(saved, { anchors: [root] }));
                    return [Bytes.Equivalence(bytes.subarray(0, original.length), original), signatures.map(({ intact }) => intact), [0, 1, 2].map((page) => read('pages', page, 'object', '/Rotate') ?? 0)];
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
            const signed = yield* Signature.sign(yield* samplePdf({}), { signer: chained, fieldName: 'Approval' });
            const { cause, reason } = yield* Signature.sign(signed, { signer: chained, fieldName: 'Late', certification: { permissions: 1 } }).pipe(Effect.flip);
            assert.instanceOf(cause, SignatureError);
            assert.deepStrictEqual([cause.code, reason], ['CERTIFICATION_NOT_FIRST', { _tag: 'Failed', engine: 'libpdf' }]);
        }),
    );

    it.effect(
        'judges a chain by its anchors, the certificates it carries, and those of the security store',
        Effect.fnUntraced(function* () {
            const { root, leaf, chained, alone } = yield* signers;
            const chain = Effect.fnUntraced(function* (signer: CryptoKeySigner, anchors: readonly Uint8Array[], stored?: Uint8Array) {
                const signed = yield* Signature.sign(yield* samplePdf({}), { signer, fieldName: 'Approval' });
                yield* stored === undefined ? Effect.void : storeCertificate(signed, stored);
                const { signatures } = yield* Signature.verify(signed, { anchors });
                return signatures.map((signature) => signature.chain);
            });
            assert.deepStrictEqual(yield* Effect.all({ carriedRoot: chain(chained, []), storedRoot: chain(alone, [], root), noRoot: chain(alone, []), anchoredRoot: chain(alone, [root]), anchoredSigner: chain(alone, [leaf]) }), {
                carriedRoot: ['Untrusted'],
                storedRoot: ['Untrusted'],
                noRoot: ['Incomplete'],
                anchoredRoot: ['Trusted'],
                anchoredSigner: ['Trusted'],
            });
        }),
    );

    it.effect(
        'does not trust a certificate of another key that copies the issuer and serial number of an anchor',
        Effect.fnUntraced(function* () {
            const { leaf, forger } = yield* signers;
            const { signatures } = yield* Signature.verify(yield* Signature.sign(yield* samplePdf({}), { signer: forger, fieldName: 'Approval' }), { anchors: [leaf] });
            assert.deepStrictEqual(signatures.map(Struct.get('chain')), ['Incomplete']);
        }),
    );

    it.effect(
        'judges an expired signer at the time a verified timestamp states',
        Effect.fnUntraced(function* () {
            const { root, expired, authority } = yield* signers;
            const verified = yield* Effect.forEach(
                [{}, { level: 'B-T', timestampAuthority: authority }] as const,
                Effect.fnUntraced(function* (options) {
                    const signed = yield* Signature.sign(yield* samplePdf({}), { signer: expired, fieldName: 'Approval', ...options });
                    const { signatures } = yield* Signature.verify(signed, { anchors: [root] });
                    return signatures.map(({ chain, timestamp }) => ({ chain, timestamp }));
                }),
            );
            assert.deepStrictEqual(verified, [[{ chain: 'Untrusted', timestamp: Option.none() }], [{ chain: 'Trusted', timestamp: Option.some({ time: DateTime.makeUnsafe('2020-06-01T12:00:00Z'), chain: 'Trusted' }) }]]);
        }),
    );

    it.effect(
        'reads the time of a document timestamp from its own token',
        Effect.fnUntraced(function* () {
            const { root, authority } = yield* signers;
            const { signatures } = yield* Signature.verify(yield* Signature.timestamp(yield* samplePdf({}), { timestampAuthority: authority }), { anchors: [root] });
            assert.deepStrictEqual(
                signatures.map(({ intact, timestamp }) => ({ intact, timestamp })),
                [{ intact: true, timestamp: Option.some({ time: DateTime.makeUnsafe('2020-06-01T12:00:00Z'), chain: 'Trusted' }) }],
            );
        }),
    );

    it.effect(
        'reads a timestamp whose authority no anchor vouches for, and does not date an expired signer by it',
        Effect.fnUntraced(function* () {
            const { root, expired, stranger } = yield* signers;
            const signed = yield* Signature.sign(yield* samplePdf({}), { signer: expired, fieldName: 'Approval', level: 'B-T', timestampAuthority: stranger });
            const { signatures } = yield* Signature.verify(signed, { anchors: [root] });
            assert.deepStrictEqual(
                signatures.map(({ chain, timestamp }) => ({ chain, timestamp })),
                [{ chain: 'Untrusted', timestamp: Option.some({ time: DateTime.makeUnsafe('2020-06-01T12:00:00Z'), chain: 'Incomplete' }) }],
            );
        }),
    );

    it.effect(
        'finds a signer its authority revoked, and trusts one no revocation list covers or names',
        Effect.fnUntraced(function* () {
            const { root, chained, revocations } = yield* signers;
            const chains = yield* Effect.forEach(
                revocations,
                Effect.fnUntraced(function* (list) {
                    const signed = yield* Signature.sign(yield* samplePdf({}), { signer: chained, fieldName: 'Approval' });
                    const extended = yield* Signature.addValidationData(signed, { revocationProvider: { getCRL: () => Promise.resolve(list) } });
                    const { signatures } = yield* Signature.verify(extended, { anchors: [root] });
                    return signatures.map(Struct.get('chain'));
                }),
            );
            assert.deepStrictEqual(chains, [['Revoked'], ['Trusted'], ['Trusted']]);
        }),
    );

    it.effect(
        'finds a changed byte and an entry hidden in the unsigned padding, and names the signer as RFC 4514 escapes it',
        Effect.fnUntraced(function* () {
            const { root, chained } = yield* signers;
            const signed = yield* Effect.flatMap(Signature.sign(yield* samplePdf({}), { signer: chained, fieldName: 'Approval' }), (document) => document.bytes);
            const padding = new TextDecoder('latin1').decode(signed).indexOf(`${'0'.repeat(64)}>`);
            const hiding = signed.map((byte, offset) => '>/Name(Mallory)  '.charCodeAt(offset - padding - 48) || byte);
            const verified = yield* Effect.forEach([signed, signed.with(10, (signed[10] ?? 0) ^ 1), hiding], (bytes) =>
                PdfDocument.open(bytes).pipe(
                    Effect.flatMap((document) => Signature.verify(document, { anchors: [root] })),
                    Effect.map(({ signatures }) => signatures.map(({ intact, signer }) => [intact, signer])),
                ),
            );
            assert.deepStrictEqual(
                verified,
                [true, false, false].map((intact) => [[intact, String.raw`CN=Alice\, Signer`]]),
            );
        }),
    );

    it.effect(
        'tells validation data, a change of content or of the title alone, and another signature apart after a signature',
        Effect.fnUntraced(function* () {
            const { root, chained } = yield* signers;
            const signed = yield* Signature.sign(yield* samplePdf({}), { signer: chained, fieldName: 'First' });
            const original = yield* signed.bytes;
            yield* storeCertificate(signed, root);
            const extended = yield* reopened(signed);
            yield* rotatePage(extended);
            const retitled = yield* reopened(extended);
            yield* retitled.use('title', (pdf) => {
                pdf.getTrailer().get('Info').put('Title', pdf.newString('Other'));
            });
            const countersigned = yield* Signature.sign(retitled, { signer: chained, fieldName: 'Second' });
            const { signatures } = yield* Signature.verify(countersigned, { anchors: [root] });
            assert.deepStrictEqual(
                signatures.map(({ field, revision, laterRevisions }) => ({ field, revision, laterRevisions })),
                [
                    { field: 'First', revision: { signed: 2, total: 6 }, laterRevisions: ['ValidationData', 'Modification', 'Modification', 'Signature'] },
                    { field: 'Second', revision: { signed: 6, total: 6 }, laterRevisions: [] },
                ],
            );
            assert.deepStrictEqual(yield* Signature.signedRevision(countersigned, 'First'), original);
        }),
    );

    it.effect.each([
        { change: 'a turned page', edit: rotatePage },
        {
            change: 'a script the document opens with',
            edit: (document: PdfDocument) =>
                document.use('script', (pdf) => {
                    pdf.getTrailer()
                        .get('Root')
                        .put('OpenAction', { S: 'JavaScript', JS: pdf.newString('app.alert(1)') });
                }),
        },
        { change: 'another value of a form field', edit: (document: PdfDocument) => FormField.fill(document, { sum: '9000' }) },
        {
            change: 'a script a page opens with',
            edit: (document: PdfDocument) =>
                document.use('script', (pdf) => {
                    pdf.findPage(0).put('AA', { O: { S: 'JavaScript', JS: pdf.newString('app.alert(1)') } });
                }),
        },
    ])(
        'calls $change saved together with validation data a modification',
        Effect.fnUntraced(function* ({ edit }) {
            const { root, chained } = yield* signers;
            const form = yield* samplePdf({});
            yield* FormField.create(form, [FormField.Definition.Text({ name: 'sum', widgets: [{ page: 0, bounds: Box.make({ x: 50, y: 300, width: 200, height: 24 }) }] })]);
            const signed = yield* Signature.sign(form, { signer: chained, fieldName: 'Approval' });
            yield* storeCertificate(signed, root);
            yield* edit(signed);
            const { signatures } = yield* Signature.verify(yield* reopened(signed), { anchors: [root] });
            assert.deepStrictEqual(signatures.flatMap(Struct.get('laterRevisions')), ['Modification']);
        }),
    );

    it.effect(
        'lists an unsigned field that holds itself once and finds no revision it signed',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            yield* FormField.create(document, [FormField.Definition.Signature({ name: 'Blank' })]);
            yield* document.use('field', (pdf) => {
                const field = pdf.getTrailer().get('Root', 'AcroForm', 'Fields', 0);
                field.put('Kids', [field]);
            });
            assert.deepStrictEqual(yield* Signature.list(document), [Signature.cases.Unsigned.make({ field: 'Blank' })]);
            const refusals = yield* Effect.forEach(['Blank', 'Absent'], (name) => Effect.flip(Signature.signedRevision(document, name)));
            assert.deepStrictEqual(
                refusals.map(({ reason }) => reason._tag),
                ['Missing', 'Missing'],
            );
        }),
    );

    it.effect(
        'leaves a signature behind when a page moves to another file, and keeps its field to sign again',
        Effect.fnUntraced(function* () {
            const { chained } = yield* signers;
            const signed = yield* Signature.sign(yield* samplePdf({}), { signer: chained, fieldName: 'Approval' });
            const assembled = yield* PdfDocument.assemble([{ document: signed }]);
            assert.deepStrictEqual([yield* Signature.list(assembled), (yield* readWithQpdf(assembled))('trailer', '/Root', '/AcroForm', '/SigFlags')], [[Signature.cases.Unsigned.make({ field: 'Approval' })], undefined]);
        }),
    );

    it.effect(
        'calls an anchor that holds no certificate malformed',
        Effect.fnUntraced(function* () {
            const { reason } = yield* Signature.verify(yield* samplePdf({}), { anchors: [new Uint8Array([0, 1])] }).pipe(Effect.flip);
            assert.deepStrictEqual(reason, { _tag: 'Malformed' });
        }),
    );
});
