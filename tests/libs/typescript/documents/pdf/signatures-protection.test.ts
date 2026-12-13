import { assert, describe, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { CryptoKeySigner, SignatureError } from '@libpdf/core';
import { Assembly } from '@rasm/pdf/assembly';
import { OptionalContent } from '@rasm/pdf/content/optional-content';
import { Document } from '@rasm/pdf/document';
import { Annotations } from '@rasm/pdf/interactive/annotations';
import { Forms } from '@rasm/pdf/interactive/forms';
import { Navigation } from '@rasm/pdf/interactive/navigation';
import { Attachments } from '@rasm/pdf/interchange/attachments';
import { Metadata } from '@rasm/pdf/interchange/metadata';
import { Encryption } from '@rasm/pdf/protection/encryption';
import { HiddenInformation } from '@rasm/pdf/protection/hidden-information';
import { Signatures } from '@rasm/pdf/protection/signatures';
import { Box } from '@rasm/vector/primitives/box';
import { Bytes, Cause, DateTime, Effect, Option } from 'effect';
import { BasicConstraints, Certificate, Extension, id_BasicConstraints, RelativeDistinguishedNames } from 'pkijs';
import { MIMEType } from 'whatwg-mimetype';
import { Fixtures } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RSA_PARAMS = { name: 'RSASSA-PKCS1-v1_5', modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' } as const;
const VALID_FROM = DateTime.toDateUtc(DateTime.makeUnsafe('2020-01-01T00:00:00Z'));
const VALID_UNTIL = DateTime.toDateUtc(DateTime.makeUnsafe('2035-01-01T00:00:00Z'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const commonNameRdn = (commonName: string): RelativeDistinguishedNames => {
    const utf8 = new TextEncoder().encode(commonName);
    const value = Bytes.concat([new Uint8Array([0x0c, utf8.length]), utf8]);
    const oid = new Uint8Array([0x06, 0x03, 0x55, 0x04, 0x03]);
    const atv = Bytes.concat([new Uint8Array([0x30, oid.length + value.length]), oid, value]);
    const set = Bytes.concat([new Uint8Array([0x31, atv.length]), atv]);
    return RelativeDistinguishedNames.fromBER(Bytes.concat([new Uint8Array([0x30, set.length]), set]));
};

const issueCertificate = (options: { readonly serial: number; readonly subject: string; readonly issuer: string; readonly publicKey: CryptoKey; readonly signingKey: CryptoKey; readonly isCa: boolean }) =>
    Effect.promise(async () => {
        const certificate = new Certificate();
        certificate.version = 2;
        certificate.serialNumber.valueBlock.valueHexView = new Uint8Array([options.serial]);
        certificate.issuer = commonNameRdn(options.issuer);
        certificate.subject = commonNameRdn(options.subject);
        certificate.notBefore.value = VALID_FROM;
        certificate.notAfter.value = VALID_UNTIL;
        await certificate.subjectPublicKeyInfo.importKey(options.publicKey);
        certificate.extensions = [
            new Extension({
                extnID: id_BasicConstraints,
                critical: true,
                extnValue: new BasicConstraints({ cA: options.isCa }).toSchema().toBER(),
            }),
        ];
        await certificate.sign(options.signingKey, 'SHA-256');
        return new Uint8Array(certificate.toSchema().toBER());
    });

const makeIdentity = Effect.fnUntraced(function* () {
    const caKeys = yield* Effect.promise(() => crypto.subtle.generateKey(RSA_PARAMS, true, ['sign', 'verify']));
    const leafKeys = yield* Effect.promise(() => crypto.subtle.generateKey(RSA_PARAMS, true, ['sign', 'verify']));
    const soloKeys = yield* Effect.promise(() => crypto.subtle.generateKey(RSA_PARAMS, true, ['sign', 'verify']));

    const caCert = yield* issueCertificate({ serial: 1, subject: 'Rasm Root CA', issuer: 'Rasm Root CA', publicKey: caKeys.publicKey, signingKey: caKeys.privateKey, isCa: true });
    const leafCert = yield* issueCertificate({ serial: 2, subject: 'Alice, Signer', issuer: 'Rasm Root CA', publicKey: leafKeys.publicKey, signingKey: caKeys.privateKey, isCa: false });
    const soloCert = yield* issueCertificate({ serial: 3, subject: 'Untrusted Self', issuer: 'Untrusted Self', publicKey: soloKeys.publicKey, signingKey: soloKeys.privateKey, isCa: false });

    return {
        caCert,
        leafCert,
        soloCert,
        leafSigner: new CryptoKeySigner(leafKeys.privateKey, leafCert, 'RSA', 'RSASSA-PKCS1-v1_5', [caCert]),
        leafOnlySigner: new CryptoKeySigner(leafKeys.privateKey, leafCert, 'RSA', 'RSASSA-PKCS1-v1_5'),
        soloSigner: new CryptoKeySigner(soloKeys.privateKey, soloCert, 'RSA', 'RSASSA-PKCS1-v1_5'),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@libpdf/core DocMDP certification patch guard and Signatures verification', () => {
    it.effect(
        'writes DocMDP /Reference TransformParams P and catalog /Perms /DocMDP when certifying',
        Effect.fnUntraced(function* () {
            const { leafSigner } = yield* makeIdentity();
            const plain = yield* Fixtures.singlePage('Certified contract');
            const certified = yield* Signatures.sign(plain, { signer: leafSigner, fieldName: 'CertSig', certification: { permissions: 1 } });

            const listed = yield* Signatures.list(certified);
            const signedFields = listed.filter(Signatures.Field.guards.Signed);
            assert.strictEqual(signedFields.length, 1);
            const [first] = signedFields;
            assert.isDefined(first);
            assert.strictEqual(first.field, 'CertSig');
            assertSome(first.certification, 1);

            const catalogCheck = yield* Document.open(certified).pipe(
                Effect.map((doc) => {
                    const docMdp = doc.getTrailer().get('Root', 'Perms', 'DocMDP');
                    const ref = docMdp.get('Reference', 0);
                    return {
                        hasDocMdp: docMdp.isDictionary(),
                        method: ref.get('TransformMethod').asName(),
                        perm: ref.get('TransformParams', 'P').asNumber(),
                        version: ref.get('TransformParams', 'V').asName(),
                    };
                }),
                Effect.scoped,
            );
            assert.deepStrictEqual(catalogCheck, { hasDocMdp: true, method: 'DocMDP', perm: 1, version: '1.2' });
        }),
    );

    it.effect(
        'rejects certifying a document that already holds a signed field with CERTIFICATION_NOT_FIRST',
        Effect.fnUntraced(function* () {
            const { leafSigner } = yield* makeIdentity();
            const plain = yield* Fixtures.singlePage('Already signed');
            const approvalSigned = yield* Signatures.sign(plain, { signer: leafSigner, fieldName: 'Approval1' });

            const error = yield* Signatures.sign(approvalSigned, { signer: leafSigner, fieldName: 'LateCert', certification: { permissions: 1 } }).pipe(Effect.flip);
            assert.deepStrictEqual(error.reason, { _tag: 'Engine', engine: 'libpdf' });
            assert.instanceOf(error.cause, SignatureError);
            assert.strictEqual(error.cause.code, 'CERTIFICATION_NOT_FIRST');
        }),
    );

    it.effect(
        'verifies trusted, untrusted, incomplete, tampered, DSS ValidationData, Modification, and second Signature histories',
        Effect.fnUntraced(function* () {
            const { caCert, leafSigner, leafOnlySigner, soloSigner } = yield* makeIdentity();
            const plain = yield* Fixtures.singlePage('Verifiable document');

            const trustedSigned = yield* Signatures.sign(plain, { signer: leafSigner, fieldName: 'Primary' });
            const trustedReport = yield* Signatures.verify(trustedSigned, { anchors: [caCert] });
            assert.strictEqual(trustedReport.history._tag, 'Valid');
            assert.strictEqual(trustedReport.signatures.length, 1);
            const [primarySig] = trustedReport.signatures;
            assert.isDefined(primarySig);
            assert.strictEqual(primarySig.field, 'Primary');
            assert.isTrue(primarySig.intact);
            assert.strictEqual(primarySig.chain, 'Trusted');
            assert.strictEqual(primarySig.signer, String.raw`CN=Alice\, Signer`);
            assert.deepStrictEqual(primarySig.later, []);

            const soloSigned = yield* Signatures.sign(plain, { signer: soloSigner, fieldName: 'Solo' });
            const untrustedReport = yield* Signatures.verify(soloSigned, { anchors: [] });
            const [soloSig] = untrustedReport.signatures;
            assert.isDefined(soloSig);
            assert.isTrue(soloSig.intact);
            assert.strictEqual(soloSig.chain, 'Untrusted');

            const incompleteSigned = yield* Signatures.sign(plain, { signer: leafOnlySigner, fieldName: 'LeafOnly' });
            const incompleteReport = yield* Signatures.verify(incompleteSigned, { anchors: [] });
            const [incompleteSig] = incompleteReport.signatures;
            assert.isDefined(incompleteSig);
            assert.isTrue(incompleteSig.intact);
            assert.strictEqual(incompleteSig.chain, 'Incomplete');

            const tampered = trustedSigned.slice();
            const firstSigned = (yield* Signatures.list(trustedSigned)).find(Signatures.Field.guards.Signed);
            assert.isDefined(firstSigned);
            const flipAt = Math.min(20, firstSigned.byteRange[1] - 1);
            tampered[flipAt] = (tampered[flipAt] ?? 0) ^ 0xff;
            const tamperedReport = yield* Signatures.verify(tampered, { anchors: [caCert] });
            assert.isFalse(tamperedReport.signatures[0]?.intact);

            const withDss = yield* Document.open(trustedSigned).pipe(
                Effect.tap((doc) =>
                    Effect.sync(() => {
                        doc.getTrailer()
                            .get('Root')
                            .put('DSS', doc.addObject({ Type: 'DSS', Certs: [doc.addStream(caCert, {})] }));
                    }),
                ),
                Effect.flatMap((doc) => Document.save(doc, Document.WriteOptions.cases.Incremental.make({}))),
                Effect.scoped,
            );
            const dssReport = yield* Signatures.verify(withDss, { anchors: [caCert] });
            assert.deepStrictEqual(dssReport.signatures[0]?.later, ['ValidationData']);

            const withContentChange = yield* Document.open(trustedSigned).pipe(
                Effect.tap((doc) => Assembly.rotate(doc, [0], 90)),
                Effect.flatMap((doc) => Document.save(doc, Document.WriteOptions.cases.Incremental.make({}))),
                Effect.scoped,
            );
            const modifiedReport = yield* Signatures.verify(withContentChange, { anchors: [caCert] });
            assert.deepStrictEqual(modifiedReport.signatures[0]?.later, ['Modification']);

            const secondSigned = yield* Signatures.sign(trustedSigned, { signer: leafSigner, fieldName: 'Counter' });
            const counterReport = yield* Signatures.verify(secondSigned, { anchors: [caCert] });
            assert.strictEqual(counterReport.signatures.length, 2);
            assert.deepStrictEqual(counterReport.signatures[0]?.later, ['Signature']);
            assert.deepStrictEqual(counterReport.signatures[1]?.later, []);

            const extracted = yield* Signatures.revision(secondSigned, 'Primary');
            assert.isBelow(extracted.length, secondSigned.length);
            const extractedReport = yield* Signatures.verify(extracted, { anchors: [caCert] });
            assert.strictEqual(extractedReport.signatures.length, 1);
            assert.deepStrictEqual(extractedReport.signatures[0]?.later, []);

            const missingField = yield* Signatures.revision(secondSigned, 'Absent').pipe(Effect.flip);
            assert.isTrue(Cause.isNoSuchElementError(missingField));
        }),
    );

    it.effect(
        'lists unsigned signature fields alongside signed ones',
        Effect.fnUntraced(function* () {
            const plain = yield* Fixtures.singlePage('Unsigned form');
            const withField = yield* Forms.create(plain, [Forms.FieldSpec.Signature({ name: 'BlankSig' })]);
            const listed = yield* Signatures.list(withField);
            assert.strictEqual(listed.length, 1);
            assert.strictEqual(listed[0]?._tag, 'Unsigned');
            assert.strictEqual(listed[0]?.field, 'BlankSig');

            const cyclic = yield* Document.open(withField).pipe(
                Effect.tap((doc) =>
                    Effect.sync(() => {
                        const field = doc.getTrailer().get('Root', 'AcroForm', 'Fields', 0);
                        field.put('Kids', [field]);
                    }),
                ),
                Effect.flatMap((doc) => Document.save(doc)),
                Effect.scoped,
            );
            assert.deepStrictEqual(yield* Signatures.list(cyclic), listed);

            const revisionErr = yield* Signatures.revision(withField, 'BlankSig').pipe(Effect.flip);
            assert.isTrue(Cause.isNoSuchElementError(revisionErr));
        }),
    );
});

describe('Encryption user vs owner password contracts', () => {
    it.effect(
        'protects a PDF with user and owner passwords, refuses user password for unprotect, and unprotects with owner password',
        Effect.fnUntraced(function* () {
            const plain = yield* Fixtures.singlePage('Confidential');
            const locked = yield* Encryption.protect(plain, { userPassword: 'user-secret', ownerPassword: 'owner-secret', permissions: { modify: false } });

            const userUnprotect = yield* Encryption.unprotect(locked, 'user-secret').pipe(Effect.flip);
            assert.strictEqual(userUnprotect.reason._tag, 'PasswordRequired');
            assert.strictEqual(userUnprotect.subject, 'owner password');

            const wrongUnprotect = yield* Encryption.unprotect(locked, 'wrong-secret').pipe(Effect.flip);
            assert.strictEqual(wrongUnprotect.reason._tag, 'PasswordRejected');

            const unlockedByOverride = yield* Encryption.unprotect(locked, 'user-secret', { ignorePermissions: true });
            const overridePages = yield* Document.open(unlockedByOverride).pipe(
                Effect.map((doc) => doc.countPages()),
                Effect.scoped,
            );
            assert.strictEqual(overridePages, 1);

            const unlocked = yield* Encryption.unprotect(locked, 'owner-secret');
            const pages = yield* Document.open(unlocked).pipe(
                Effect.map((doc) => doc.countPages()),
                Effect.scoped,
            );
            assert.strictEqual(pages, 1);
        }),
    );
});

describe('HiddenInformation detection and selective removal across all 9 categories', () => {
    it.effect(
        'finds all 9 hidden information categories, hidden OCGs, and revisions, then removes only chosen categories',
        Effect.fnUntraced(function* () {
            const base = yield* Fixtures.singlePage('Clean body text');
            const withForm = yield* Forms.create(base, [Forms.FieldSpec.Text({ name: 'note', widgets: [{ page: 0, bounds: Box.make({ x: 50, y: 50, width: 120, height: 24 }) }] })]);

            const populatedBytes = yield* Document.open(withForm).pipe(
                Effect.tap((doc) => Metadata.write(doc, { info: { Title: 'Hidden Title', Author: 'Audit' } })),
                Effect.tap((doc) => Attachments.add(doc, { name: 'secret.txt', media: new MIMEType('text/plain'), bytes: new TextEncoder().encode('hidden') })),
                Effect.tap((doc) => Annotations.add(doc, { page: 0 }, Annotations.Annotation.cases.Text.make({ rect: Box.make({ x: 100, y: 100, width: 24, height: 24 }), contents: 'Review note' }))),
                Effect.tap((doc) => Navigation.setOutline(doc, [Navigation.Item.make({ title: 'Chapter 1', target: Navigation.Target.cases.Internal.make({ page: 0, view: Navigation.View.cases.Fit.make({}) }), open: true, children: [] })])),
                Effect.tap((doc) => Navigation.link(doc, 0, { bounds: Box.make({ x: 10, y: 10, width: 60, height: 20 }), target: Navigation.Target.cases.External.make({ uri: new URL('https://example.com') }) })),
                Effect.tap((doc) => OptionalContent.create(doc, { name: 'SecretLayer', visible: false })),
                Effect.tap((doc) =>
                    Effect.sync(() => {
                        const root = doc.getTrailer().get('Root');
                        root.put('OpenAction', doc.addObject({ Type: 'Action', S: 'JavaScript', JS: doc.newString('app.alert(1);') }));
                        root.put('PieceInfo', doc.addObject({ AppPrivate: { LastModified: doc.newString('D:20260101000000Z') } }));
                        doc.findPage(0).put('Thumb', doc.addStream(new Uint8Array([0]), { Width: 1, Height: 1, ColorSpace: 'DeviceGray', BitsPerComponent: 8 }));
                    }),
                ),
                Effect.flatMap((doc) => Document.save(doc, Document.WriteOptions.cases.Incremental.make({}))),
                Effect.scoped,
            );

            const before = yield* Document.open(populatedBytes).pipe(Effect.flatMap(HiddenInformation.find), Effect.scoped);
            HiddenInformation.Category.literals.forEach((category) => {
                assert.isAbove(before.found.get(category) ?? 0, 0, `expected ${category} to be detected`);
            });
            assert.strictEqual(before.hiddenGroups, 1);
            assert.isAtLeast(before.revisions, 1);

            const scrubbedBytes = yield* Document.open(populatedBytes).pipe(
                Effect.flatMap((doc) => HiddenInformation.remove(doc, new Set(['Metadata', 'Scripts', 'Comments', 'PrivateData', 'Thumbnails']))),
                Effect.scoped,
            );

            const after = yield* Document.open(scrubbedBytes).pipe(Effect.flatMap(HiddenInformation.find), Effect.scoped);
            assert.strictEqual(after.revisions, 0);
            assert.isUndefined(after.found.get('Scripts'));
            assert.isUndefined(after.found.get('Comments'));
            assert.isUndefined(after.found.get('PrivateData'));
            assert.isUndefined(after.found.get('Thumbnails'));
            assert.isAbove(after.found.get('Bookmarks') ?? 0, 0);
            assert.isAbove(after.found.get('Links') ?? 0, 0);
            assert.isAbove(after.found.get('Attachments') ?? 0, 0);
            assert.isAbove(after.found.get('FormFields') ?? 0, 0);
            assertNone(Option.fromUndefinedOr(after.found.get('Metadata')));
        }),
    );
});
