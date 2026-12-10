import { CryptoKeySigner } from '@libpdf/core';
import { Integer, Utf8String } from 'asn1js';
import { DateTime, Effect } from 'effect';
import { AttributeTypeAndValue, Certificate, RelativeDistinguishedNames, Time } from 'pkijs';

// --- [OPERATIONS] ----------------------------------------------------------------------

const PdfIdentity = Effect.fnUntraced(function* () {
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
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfIdentity };
