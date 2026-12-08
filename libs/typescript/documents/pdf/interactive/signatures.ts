import type { PDF, SignOptions, SignWarning, SubFilter as Format, TimestampOptions, ValidationDataOptions } from '@libpdf/core';
import { Array, Bytes, Cause, DateTime, Effect, Equal, Number, Option, Order, Record, Schema, Struct } from 'effect';
import { Hex } from 'effect/encoding';
import type { PDFDocument, PDFObject } from 'mupdf';
import type { Certificate, CertificateChainValidationEngine, SignedData } from 'pkijs';
import { Document } from '#/document';
import { PdfError } from '#/errors';
import { Comparison } from '#/pages/comparison';

// --- [TYPES] ---------------------------------------------------------------------------

type Pkijs = Effect.Success<typeof pkijs>;

type Stamp = (engine: Pkijs, cms: SignedData, data: ArrayBuffer) => Option.Option<{ readonly token: SignedData; readonly imprinted: ArrayBuffer }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUB_FILTERS = ['adbe.x509.rsa_sha1', 'adbe.pkcs7.sha1', 'adbe.pkcs7.detached', 'ETSI.CAdES.detached', 'ETSI.RFC3161'] as const;
const PERMISSIONS = [1, 2, 3] as const satisfies readonly NonNullable<SignOptions['certification']>['permissions'][];
const DOC_MDP = { method: 'DocMDP', permissions: 2 } as const;
const SHORT_NAMES: Readonly<Record<string, string>> = { '2.5.4.3': 'CN', '2.5.4.7': 'L', '2.5.4.8': 'ST', '2.5.4.10': 'O', '2.5.4.11': 'OU', '2.5.4.6': 'C', '2.5.4.9': 'STREET', '0.9.2342.19200300.100.1.25': 'DC', '0.9.2342.19200300.100.1.1': 'UID' };
const RESERVED = /[",+;<>\\]|^[ #]| $/gu;
const CONTENTS = /^<[\s\dA-Fa-f]*>$/u;
const END_OF_FILE = /%%EOF(?:\r\n|\r|\n)?/gu;
const MUPDF = { _tag: 'Engine', engine: 'mupdf' } as const satisfies PdfError['reason'];
const PKIJS = { _tag: 'Engine', engine: 'pkijs' } as const satisfies PdfError['reason'];

// --- [MODELS] --------------------------------------------------------------------------

const Natural = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));

const Revision = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));

const SubFilter = Schema.Literals<[Format] extends [(typeof SUB_FILTERS)[number]] ? typeof SUB_FILTERS : never>(SUB_FILTERS);

const FieldType = Schema.Literal('Sig');

const Dictionary = Schema.Struct({
    subFilter: SubFilter,
    byteRange: Schema.Tuple([Natural, Natural, Natural, Natural]),
    contents: Schema.Uint8Array,
    certification: Schema.Option(Schema.Literals(PERMISSIONS)),
});

const Field = Schema.TaggedUnion({
    Unsigned: { field: Schema.String },
    Signed: { field: Schema.String, ...Struct.omit(Dictionary.fields, ['contents']), revision: Revision },
});

const Later = Schema.Literals(['ValidationData', 'Signature', 'Modification']);

const History = Schema.TaggedUnion({ Valid: {}, Violated: { revision: Revision } });

class Verification extends Schema.Opaque<Verification>()(
    Schema.Struct({
        history: History,
        signatures: Schema.Array(
            Schema.Struct({
                field: Schema.String,
                intact: Schema.Boolean,
                signer: Schema.String,
                signedAt: Schema.Option(Schema.DateTimeUtc),
                chain: Schema.Literals(['Trusted', 'Untrusted', 'Incomplete']),
                revision: Schema.Struct({ signed: Revision, total: Revision }),
                later: Schema.Array(Later),
            }),
        ),
    }),
) {}

const Catalog = Schema.Record(Schema.String, Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const libpdf = Effect.tryPromise({ try: () => import('@libpdf/core'), catch: PdfError.of({ _tag: 'Unavailable' }, '@libpdf/core') });

const pkijs = Effect.tryPromise({ try: () => import('pkijs'), catch: PdfError.of({ _tag: 'Unavailable' }, 'pkijs') });

const items = (array: PDFObject): readonly PDFObject[] =>
    Array.allocate(array.length)
        .keys()
        .map((index) => array.get(index))
        .toArray();

const terminals = (node: PDFObject, parents: readonly string[], seen: ReadonlySet<number>): readonly { readonly name: string; readonly node: PDFObject }[] => {
    const title = node.get('T');
    const name = title.isString() ? [...parents, title.asString()] : parents;
    const kids = items(node.get('Kids')).filter((kid) => kid.get('T').isString() && !(kid.isIndirect() && seen.has(kid.asIndirect())));
    return Array.isArrayNonEmpty(kids) ? kids.flatMap((kid) => terminals(kid, name, kid.isIndirect() ? seen.union(new Set([kid.asIndirect()])) : seen)) : [{ name: name.join('.'), node }];
};

const cut = (bytes: Uint8Array, end: number) => Effect.map(Document.open(bytes.subarray(0, end)), (document) => ({ end, document, version: document.countVersions() }));

const listed = Effect.fnUntraced(function* (bytes: Uint8Array) {
    const document = yield* Document.open(bytes);
    const read = yield* Effect.try({
        try: () =>
            items(document.getTrailer().get('Root', 'AcroForm', 'Fields'))
                .flatMap((root) => terminals(root, [], new Set()))
                .filter(({ node }) => Schema.is(FieldType)(node.getInheritable('FT').asName()))
                .map(({ name, node }) => ({
                    field: name,
                    signature: Option.liftPredicate(node.getInheritable('V'), (value) => value.isDictionary()).pipe(
                        Option.map((signature) => ({
                            subFilter: signature.get('SubFilter').asName(),
                            byteRange: items(signature.get('ByteRange')).map((entry) => (entry.isInteger() ? entry.asNumber() : undefined)),
                            contents: signature.get('Contents').asByteString(),
                            certification: Array.findFirst(items(signature.get('Reference')), (reference) => reference.get('TransformMethod').asName() === DOC_MDP.method).pipe(
                                Option.map((reference) => reference.get('TransformParams', 'P')),
                                Option.map((permissions) => (permissions.isNumber() ? permissions.asNumber() : DOC_MDP.permissions)),
                            ),
                        })),
                    ),
                })),
        catch: PdfError.of(MUPDF, 'signature fields'),
    });
    const fields = yield* Effect.forEach(read, ({ field, signature }) =>
        signature.pipe(
            Option.map((raw) =>
                Schema.decodeUnknownEffect(Dictionary)(raw).pipe(
                    Effect.mapError(PdfError.of({ _tag: 'Malformed' }, `signature field ${field}`)),
                    Effect.flatMap((held) => Effect.map(cut(bytes, held.byteRange[2] + held.byteRange[3]), (revision) => ({ ...held, revision }))),
                ),
            ),
            Effect.transposeOption,
            Effect.map((dictionary) => ({ field, signature: dictionary })),
        ),
    );
    return { document, fields, signed: Array.getSomes(fields.map(({ field, signature }) => Option.map(signature, (held) => ({ field, ...held })))) };
});

const examine = (engine: Pkijs, { cms, data, subject }: { readonly cms: SignedData; readonly data: ArrayBuffer; readonly subject: string }) =>
    Effect.tryPromise({ try: () => cms.verify({ signer: 0, data, extendedMode: true }), catch: (cause) => (cause instanceof engine.SignedDataVerifyError ? cause : PdfError.of(PKIJS, subject)(cause)) }).pipe(
        Effect.map(({ signatureVerified, signerCertificate, date }) => ({ intact: signatureVerified === true, certificate: Option.fromNullishOr(signerCertificate), date: Option.fromUndefinedOr(date) })),
        Effect.catchIf(
            (failure) => failure instanceof engine.SignedDataVerifyError,
            ({ signerCertificate }) => Effect.succeed({ intact: false, certificate: Option.fromNullishOr(signerCertificate), date: Option.none<Date>() }),
        ),
    );

const rooted = (validation: CertificateChainValidationEngine, certificate: Certificate, path: ReadonlySet<Certificate>): Effect.Effect<'Untrusted' | 'Incomplete', PdfError> =>
    Effect.tryPromise({ try: () => validation.defaultFindIssuer(certificate, validation), catch: PdfError.of(PKIJS, 'certificate issuer') }).pipe(
        Effect.flatMap((issuers) =>
            Option.match(Array.head(issuers), {
                onNone: () => Effect.succeed('Incomplete' as const),
                onSome: (issuer) => (path.has(issuer) ? Effect.succeed('Untrusted' as const) : rooted(validation, issuer, path.union(new Set([issuer])))),
            }),
        ),
    );

const attached: Stamp = (engine, cms) =>
    Option.flatMap(Array.head(cms.signerInfos), (signer) =>
        Option.fromNullishOr<unknown>(signer.unsignedAttrs?.attributes.find(({ type }) => type === '1.2.840.113549.1.9.16.2.14')?.values[0]).pipe(
            Option.map((schema) => ({ token: new engine.SignedData({ schema: new engine.ContentInfo({ schema }).content }), imprinted: signer.signature.valueBlock.valueHexView.slice().buffer })),
        ),
    );

const STAMPS = {
    'adbe.x509.rsa_sha1': Option.none(),
    'adbe.pkcs7.sha1': Option.none(),
    'adbe.pkcs7.detached': Option.some(attached),
    'ETSI.CAdES.detached': Option.some(attached),
    'ETSI.RFC3161': Option.some<Stamp>((_, cms, data) => Option.some({ token: cms, imprinted: data })),
} as const satisfies Record<typeof SubFilter.Type, Option.Option<Stamp>>;

const catalog = (document: PDFDocument) => Effect.try({ try: (): unknown => document.getTrailer().get('Root').resolve().asJS(), catch: PdfError.of(MUPDF, 'catalog') }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Catalog)), Effect.mapError(PdfError.of({ _tag: 'Malformed' }, 'catalog')));

const write = Effect.fnUntraced(function* (bytes: Uint8Array, subject: string, run: (document: PDF) => Promise<{ readonly bytes: Uint8Array; readonly warnings: readonly SignWarning[] }>) {
    const engine = yield* libpdf;
    const document = yield* Effect.tryPromise({ try: () => engine.PDF.load(bytes), catch: PdfError.of({ _tag: 'Malformed' }, 'document') });
    const { bytes: written, warnings } = yield* Effect.tryPromise({ try: () => run(document), catch: (cause) => PdfError.of(cause instanceof engine.TimestampError ? { _tag: 'Unavailable' } : { _tag: 'Engine', engine: 'libpdf' }, subject)(cause) });
    yield* Effect.forEach(warnings, ({ code, message }) => Effect.logWarning(message).pipe(Effect.annotateLogs({ code, subject })), { discard: true });
    return written;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Signatures = {
    SubFilter,
    Field,
    History,
    Verification,
    list: Effect.fn('Signatures.list')(function* (bytes: Uint8Array) {
        const { fields } = yield* listed(bytes);
        return fields.map(({ field, signature }) =>
            Option.match(signature, {
                onNone: () => Field.cases.Unsigned.make({ field }),
                onSome: ({ subFilter, byteRange, certification, revision }) => Field.cases.Signed.make({ field, subFilter, byteRange, certification, revision: revision.version }),
            }),
        );
    }, Effect.scoped),
    sign: Effect.fn('Signatures.sign')(function* (bytes: Uint8Array, options: SignOptions) {
        return yield* write(bytes, 'signature', (document) => document.sign(options));
    }),
    timestamp: Effect.fn('Signatures.timestamp')(function* (bytes: Uint8Array, options: TimestampOptions) {
        return yield* write(bytes, 'document timestamp', (document) => document.addTimestamp(options));
    }),
    validationData: Effect.fn('Signatures.validationData')(function* (bytes: Uint8Array, options?: ValidationDataOptions) {
        return yield* write(bytes, 'validation data', (document) => document.addValidationData(options));
    }),
    verify: Effect.fn('Signatures.verify')(function* (bytes: Uint8Array, trust: { readonly anchors: readonly Uint8Array[] }) {
        const engine = yield* pkijs;
        const { document, signed } = yield* listed(bytes);
        const total = document.countVersions();
        const text = new TextDecoder('latin1').decode(bytes);
        const certificate = (raw: Uint8Array, subject: string) => Effect.try({ try: () => engine.Certificate.fromBER(raw.slice()), catch: PdfError.of({ _tag: 'Malformed' }, subject) });
        const anchors = yield* Effect.forEach(trust.anchors, (anchor) => certificate(anchor, 'trust anchor'));
        const stored = yield* Effect.try({ try: () => items(document.getTrailer().get('Root', 'DSS', 'Certs')), catch: PdfError.of(MUPDF, 'document security store') }).pipe(
            Effect.flatMap(Effect.forEach((stream) => Document.acquire(() => stream.readStream(), 'document security store').pipe(Effect.flatMap((buffer) => certificate(buffer.asUint8Array(), 'document security store certificate'))))),
        );
        const earliest = Array.match(signed, {
            onEmpty: () => ({ end: bytes.length, version: total }),
            onNonEmpty: (held) =>
                Array.min(
                    Array.map(held, ({ revision }) => revision),
                    Order.mapInput(Number.Order, ({ version }: { readonly version: number }) => version),
                ),
        });
        const later = yield* Effect.forEach(
            text
                .matchAll(END_OF_FILE)
                .map((match) => match.index + match[0].length)
                .filter((end) => end > earliest.end && end < bytes.length && !signed.some(({ revision }) => revision.end === end))
                .toArray(),
            (end) => cut(bytes, end),
        );
        const revisions = new Map([...signed.map(({ revision }) => revision), ...later, { end: bytes.length, document, version: total }].map((revision) => [revision.version, revision.document]));
        const signing = new Set(signed.map(({ revision }) => revision.version));
        const kinds = yield* Effect.forEach(
            Array.allocate(total - earliest.version)
                .keys()
                .map((offset) => earliest.version + offset + 1)
                .toArray(),
            (version) =>
                signing.has(version)
                    ? Effect.succeed('Signature' as const)
                    : Option.match(Option.all([Option.fromUndefinedOr(revisions.get(version - 1)), Option.fromUndefinedOr(revisions.get(version))]), {
                          onNone: () => Effect.succeed('Modification' as const),
                          onSome: Effect.fnUntraced(function* ([before, after]) {
                              const [prior, next] = yield* Effect.all([catalog(before), catalog(after)]);
                              const secured = Record.has(next, 'DSS') && !Equal.equals(Record.get(prior, 'DSS'), Record.get(next, 'DSS')) && Equal.equals(Struct.omit(prior, ['DSS']), Struct.omit(next, ['DSS']));
                              const unchanged = secured
                                  ? yield* Effect.map(Effect.all([Comparison.text(before, after), Comparison.structure(before, after)]), ([changes, { pages, differences }]) => !Array.isReadonlyArrayNonEmpty(changes) && !Array.isReadonlyArrayNonEmpty(differences) && pages.before === pages.after)
                                  : false;
                              return unchanged ? ('ValidationData' as const) : ('Modification' as const);
                          }),
                      }),
        );
        const signatures = yield* Effect.forEach(
            signed,
            Effect.fnUntraced(function* ({ field, subFilter, byteRange: [start, first, resume, second], contents, revision: { version } }) {
                const subject = `signature field ${field}`;
                const stamp = yield* Effect.fromOption(STAMPS[subFilter], () => PdfError.of({ _tag: 'Unsupported', engine: 'pkijs' }, `${subject} ${subFilter}`)());
                const cms = yield* Effect.try({ try: () => new engine.SignedData({ schema: engine.ContentInfo.fromBER(contents.slice()).content }), catch: PdfError.of({ _tag: 'Malformed' }, subject) });
                const data = Bytes.concat([bytes.subarray(start, start + first), bytes.subarray(resume, resume + second)]).buffer;
                const signature = yield* examine(engine, { cms, data, subject });
                const signer = yield* Effect.fromOption(signature.certificate, () => PdfError.of({ _tag: 'Malformed' }, `${subject} signer certificate`)());
                const stamped = yield* Effect.try({ try: () => stamp(engine, cms, data), catch: PdfError.of({ _tag: 'Malformed' }, `${subject} timestamp token`) }).pipe(
                    Effect.flatMap((token) =>
                        token.pipe(
                            Option.map(({ token: held, imprinted }) => examine(engine, { cms: held, data: imprinted, subject: `${subject} timestamp token` })),
                            Effect.transposeOption,
                        ),
                    ),
                );
                const signedAt = Option.flatMap(stamped, ({ intact, date }) => Option.filter(date, () => intact));
                const validation = new engine.CertificateChainValidationEngine({
                    trustedCerts: [...anchors],
                    certs: [...Array.getSomes([...(cms.certificates ?? []).filter((held) => held instanceof engine.Certificate), ...stored].map((candidate) => Option.fromNullishOr(engine.checkCA(candidate, signer)))), signer],
                    ...Record.getSomes({ checkDate: signedAt }),
                });
                const anchored = anchors.some((anchor) => anchor.issuer.isEqual(signer.issuer) && anchor.serialNumber.isEqual(signer.serialNumber));
                const { result } = anchored ? { result: true } : yield* Effect.tryPromise({ try: () => validation.verify(), catch: PdfError.of(PKIJS, 'certificate chain') });
                return {
                    field,
                    intact: signature.intact && start === 0 && CONTENTS.test(text.slice(start + first, resume)),
                    signer: signer.subject.typesAndValues
                        .toReversed()
                        .map(({ type, value }) =>
                            Option.match(Record.get(SHORT_NAMES, type), {
                                onNone: () => `${type}=#${Hex.encode(new Uint8Array(value.toBER()))}`,
                                onSome: (short) => `${short}=${value.valueBlock.value.replaceAll(RESERVED, (character) => `\\${character}`)}`,
                            }),
                        )
                        .join(','),
                    signedAt: Option.map(signedAt, DateTime.fromDateUnsafe),
                    chain: result ? ('Trusted' as const) : yield* rooted(validation, signer, new Set([signer])),
                    revision: { signed: version, total },
                    later: kinds.slice(version - earliest.version),
                };
            }),
        );
        const violated = document.validateChangeHistory();
        return Verification.make({ history: violated === 0 ? History.cases.Valid.make({}) : History.cases.Violated.make({ revision: total - violated + 1 }), signatures });
    }, Effect.scoped),
    revision: Effect.fn('Signatures.revision')(function* (bytes: Uint8Array, field: string) {
        const { signed } = yield* listed(bytes);
        const { revision } = yield* Effect.fromOption(
            Array.findFirst(signed, (held) => held.field === field),
            () => new Cause.NoSuchElementError(`signature field ${field} absent or unsigned`),
        );
        return bytes.slice(0, revision.end);
    }, Effect.scoped),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Signatures };
