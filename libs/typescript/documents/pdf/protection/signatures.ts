import type { PDF, SignOptions, SignResult, SubFilter as Format, TimestampOptions, ValidationDataOptions } from '@libpdf/core';
import { Array, Bytes, Cause, DateTime, Effect, Equal, Function, flow, HashSet, Option, Order, Record, Result, Schema, Struct } from 'effect';
import { Hex } from 'effect/encoding';
import type { PDFDocument, PDFObject } from 'mupdf';
import type { Certificate, CertificateChainValidationEngine, SignedData } from 'pkijs';
import { Comparison } from '#/comparison';
import { Document } from '#/document';
import { PdfError } from '#/errors';
import { Libpdf } from '#/libpdf';
import { PdfObject } from '#/pdf-object';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STAMPS = {
    'adbe.x509.rsa_sha1': undefined,
    'adbe.pkcs7.sha1': undefined,
    'adbe.pkcs7.detached': 'attribute',
    'ETSI.CAdES.detached': 'attribute',
    'ETSI.RFC3161': 'contents',
} as const satisfies Record<string, string | undefined> & Record<Format, string>;
const PERMISSIONS = [1, 2, 3] as const satisfies readonly NonNullable<SignOptions['certification']>['permissions'][];
const DOC_MDP = { method: 'DocMDP', permissions: 2 } as const;
const SHORT_NAMES: Readonly<Record<string, string>> = { '2.5.4.3': 'CN', '2.5.4.7': 'L', '2.5.4.8': 'ST', '2.5.4.10': 'O', '2.5.4.11': 'OU', '2.5.4.6': 'C', '2.5.4.9': 'STREET', '0.9.2342.19200300.100.1.25': 'DC', '0.9.2342.19200300.100.1.1': 'UID' };
const RESERVED = /[",+;<>\\]|^[ #]| $/gu;
const CONTENTS = /^<[\s\dA-F]*>$/iu;
const END_OF_FILE = /%%EOF(?:\r\n|\r|\n)?/gu;
const MUPDF = { _tag: 'Engine', engine: 'mupdf' } as const satisfies PdfError['reason'];
const PKIJS = { _tag: 'Engine', engine: 'pkijs' } as const satisfies PdfError['reason'];

// --- [MODELS] --------------------------------------------------------------------------

const Revision = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));

const SubFilter = Schema.Literals(Struct.keys(STAMPS));

const Dictionary = Schema.Struct({
    subFilter: SubFilter,
    byteRange: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural, Schema.Natural]),
    contents: Schema.Uint8Array,
    certification: Schema.Option(Schema.Literals(PERMISSIONS)),
});

const Field = Schema.TaggedUnion({
    Unsigned: { field: Schema.String },
    Signed: { field: Schema.String, ...Struct.omit(Dictionary.fields, ['contents']), revision: Revision },
});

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
                later: Schema.Array(Schema.Literals(['ValidationData', 'Signature', 'Modification'])),
            }),
        ),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeDictionary = Schema.decodeUnknownEffect(Dictionary);

const pkijs = Effect.tryPromise({ try: () => import('pkijs'), catch: PdfError.from({ _tag: 'Unavailable' }, 'pkijs') });

const terminals = (node: PDFObject, parents: readonly string[] = [], seen: HashSet.HashSet<number> = HashSet.empty()): readonly { readonly field: string; readonly node: PDFObject }[] => {
    const path = [...parents, ...Option.toArray(PdfObject.text(node.get('T')))];
    const visited = node.isIndirect() ? HashSet.add(seen, node.asIndirect()) : seen;
    return Array.match(
        PdfObject.elements(node.get('Kids')).filter((kid) => (!kid.isIndirect() || !HashSet.has(visited, kid.asIndirect())) && kid.get('T').isString()),
        {
            onEmpty: () => [{ field: path.join('.'), node }],
            onNonEmpty: (kids) => kids.flatMap((kid) => terminals(kid, path, visited)),
        },
    );
};

const cut = (bytes: Uint8Array, end: number) => Effect.map(Document.open(bytes.subarray(0, end)), (document) => ({ end, document, version: document.countVersions() }));

const listed = Effect.fnUntraced(function* (bytes: Uint8Array) {
    const document = yield* Document.open(bytes);
    const read = yield* Effect.try({
        try: () =>
            PdfObject.elements(document.getTrailer().get('Root', 'AcroForm', 'Fields'))
                .flatMap((root) => terminals(root))
                .filter(({ node }) => node.getInheritable('FT').asName() === 'Sig')
                .map(({ field, node }) => ({
                    field,
                    signature: Option.liftPredicate(node.getInheritable('V'), (value) => value.isDictionary()).pipe(
                        Option.map((signature) => ({
                            subFilter: signature.get('SubFilter').asName(),
                            byteRange: PdfObject.elements(signature.get('ByteRange')).map((entry) => (entry.isInteger() ? entry.asNumber() : undefined)),
                            contents: signature.get('Contents').asByteString(),
                            certification: Array.findFirst(PdfObject.elements(signature.get('Reference')), (reference) => reference.get('TransformMethod').asName() === DOC_MDP.method).pipe(
                                Option.map((reference) => reference.get('TransformParams', 'P')),
                                Option.map((permissions) => (permissions.isNumber() ? permissions.asNumber() : DOC_MDP.permissions)),
                            ),
                        })),
                    ),
                })),
        catch: PdfError.from(MUPDF, 'signature fields'),
    });
    const fields = yield* Effect.forEach(read, ({ field, signature }) =>
        signature.pipe(
            Option.map((raw) =>
                decodeDictionary(raw).pipe(
                    Effect.mapError(PdfError.from({ _tag: 'Malformed' }, `signature field ${field}`)),
                    Effect.flatMap((held) => Effect.map(cut(bytes, held.byteRange[2] + held.byteRange[3]), (revision) => ({ field, ...held, revision }))),
                ),
            ),
            Effect.transposeOption,
            Effect.map((dictionary) => ({ field, signature: dictionary })),
        ),
    );
    return { document, fields, signed: Array.filterMap(fields, ({ signature }) => Result.fromOption(signature, Function.constVoid)) };
});

const examine = (engine: Effect.Success<typeof pkijs>, { cms, data, subject }: { readonly cms: SignedData; readonly data: ArrayBuffer; readonly subject: string }) =>
    Effect.tryPromise({ try: () => cms.verify({ signer: 0, data, extendedMode: true }), catch: (cause) => (cause instanceof engine.SignedDataVerifyError ? cause : PdfError.of(PKIJS, subject, cause)) }).pipe(
        Effect.catchIf((failure) => failure instanceof engine.SignedDataVerifyError, Effect.succeed),
        Effect.map(({ signatureVerified, signerCertificate, date }) => ({
            intact: signatureVerified === true,
            certificate: Option.fromNullishOr(signerCertificate),
            signedAt: signatureVerified === true ? Option.fromUndefinedOr(date) : Option.none(),
        })),
    );

const rooted = (validation: CertificateChainValidationEngine, certificate: Certificate, path: HashSet.HashSet<Certificate> = HashSet.empty()): Effect.Effect<'Untrusted' | 'Incomplete', PdfError> =>
    HashSet.has(path, certificate)
        ? Effect.succeed('Untrusted')
        : Effect.tryPromise({ try: () => validation.defaultFindIssuer(certificate, validation), catch: PdfError.from(PKIJS, 'certificate issuer') }).pipe(
              Effect.flatMap(Array.match({ onEmpty: () => Effect.succeed('Incomplete' as const), onNonEmpty: ([issuer]) => rooted(validation, issuer, HashSet.add(path, certificate)) })),
          );

const catalog = flow(
    (document: PDFDocument) => Effect.try({ try: (): unknown => document.getTrailer().get('Root').resolve().asJS(), catch: PdfError.from(MUPDF, 'catalog') }),
    Effect.flatMap(flow(Schema.decodeUnknownEffect(Schema.Record(Schema.String, Schema.Unknown)), Effect.mapError(PdfError.from({ _tag: 'Malformed' }, 'catalog')))),
);

const write = Effect.fnUntraced(function* (bytes: Uint8Array, subject: string, run: (document: PDF) => Promise<Pick<SignResult, 'bytes' | 'warnings'>>) {
    const [{ TimestampError }, document] = yield* Effect.all([Libpdf.engine, Libpdf.load(bytes)]);
    const { bytes: written, warnings } = yield* Effect.tryPromise({
        try: () => run(document),
        catch: (cause) => PdfError.of(cause instanceof TimestampError ? { _tag: 'Unavailable' } : { _tag: 'Engine', engine: 'libpdf' }, subject, cause),
    });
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
                onSome: ({ contents: _, revision, ...held }) => Field.cases.Signed.make({ ...held, revision: revision.version }),
            }),
        );
    }, Effect.scoped),
    sign: Effect.fn('Signatures.sign')((bytes: Uint8Array, options: SignOptions) => write(bytes, 'signature', (document) => document.sign(options))),
    timestamp: Effect.fn('Signatures.timestamp')((bytes: Uint8Array, options: TimestampOptions) => write(bytes, 'document timestamp', (document) => document.addTimestamp(options))),
    validationData: Effect.fn('Signatures.validationData')((bytes: Uint8Array, options?: ValidationDataOptions) => write(bytes, 'validation data', (document) => document.addValidationData(options))),
    verify: Effect.fn('Signatures.verify')(function* (bytes: Uint8Array, trust: { readonly anchors: readonly Uint8Array[] }) {
        const engine = yield* pkijs;
        const { document, signed } = yield* listed(bytes);
        const total = document.countVersions();
        const text = new TextDecoder('latin1').decode(bytes);
        const certificate = (raw: Uint8Array, subject: string) => Effect.try({ try: () => engine.Certificate.fromBER(raw.slice()), catch: PdfError.from({ _tag: 'Malformed' }, subject) });
        const anchors = yield* Effect.forEach(trust.anchors, (anchor) => certificate(anchor, 'trust anchor'));
        const stored = yield* Effect.try({ try: () => PdfObject.elements(document.getTrailer().get('Root', 'DSS', 'Certs')), catch: PdfError.from(MUPDF, 'document security store') }).pipe(
            Effect.flatMap(Effect.forEach((stream) => Document.acquire(() => stream.readStream(), 'document security store').pipe(Effect.flatMap((buffer) => certificate(buffer.asUint8Array(), 'document security store certificate'))))),
        );
        const whole = { end: bytes.length, document, version: total };
        const sealed = signed.map(Struct.get('revision'));
        const earliest = Array.match(sealed, { onEmpty: () => whole, onNonEmpty: (held) => Array.min(held, Order.Struct({ version: Order.Number })) });
        const ends = HashSet.fromIterable(sealed.map(Struct.get('end')));
        const later = yield* Effect.forEach(
            text
                .matchAll(END_OF_FILE)
                .map((match) => match.index + match[0].length)
                .filter((end) => end > earliest.end && end < bytes.length && !HashSet.has(ends, end)),
            (end) => cut(bytes, end),
        );
        const revisions = new Map([...sealed, ...later, whole].map((revision) => [revision.version, revision.document]));
        const signing = HashSet.fromIterable(sealed.map(Struct.get('version')));
        const kinds = yield* Effect.forEach(
            Array.allocate(total - earliest.version)
                .keys()
                .map((offset) => earliest.version + offset + 1),
            (version) =>
                HashSet.has(signing, version)
                    ? Effect.succeed('Signature' as const)
                    : Option.match(Option.all([Option.fromUndefinedOr(revisions.get(version - 1)), Option.fromUndefinedOr(revisions.get(version))]), {
                          onNone: () => Effect.succeed('Modification' as const),
                          onSome: Effect.fnUntraced(function* ([before, after]) {
                              const [{ DSS: held, ...prior }, { DSS: store, ...next }] = yield* Effect.all([catalog(before), catalog(after)]);
                              const compared = yield* store !== undefined && !Equal.equals(held, store) && Equal.equals(prior, next) ? Effect.asSome(Effect.all([Comparison.text(before, after), Comparison.structure(before, after)])) : Effect.succeedNone;
                              return Option.exists(compared, ([changes, { pages, differences }]) => Array.isReadonlyArrayEmpty(changes) && Array.isReadonlyArrayEmpty(differences) && pages.before === pages.after) ? ('ValidationData' as const) : ('Modification' as const);
                          }),
                      }),
        );
        const signatures = yield* Effect.forEach(
            signed,
            Effect.fnUntraced(function* ({ field, subFilter, byteRange: [start, first, resume, second], contents, revision: { version } }) {
                const subject = `signature field ${field}`;
                const stamp = yield* Effect.fromOption(Option.fromUndefinedOr(STAMPS[subFilter]), () => PdfError.of({ _tag: 'Unsupported', engine: 'pkijs' }, `${subject} ${subFilter}`));
                const cms = yield* Effect.try({ try: () => new engine.SignedData({ schema: engine.ContentInfo.fromBER(contents.slice()).content }), catch: PdfError.from({ _tag: 'Malformed' }, subject) });
                const data = Bytes.concat([bytes.subarray(start, start + first), bytes.subarray(resume, resume + second)]).buffer;
                const signature = yield* examine(engine, { cms, data, subject });
                const signer = yield* Effect.fromOption(signature.certificate, () => PdfError.of({ _tag: 'Malformed' }, `${subject} signer certificate`));
                const signedAt = yield* {
                    contents: Effect.succeed(signature.signedAt),
                    attribute: Effect.try({
                        try: () =>
                            Option.flatMap(Array.head(cms.signerInfos), ({ signature: imprinted, unsignedAttrs }) =>
                                Option.fromNullishOr<unknown>(unsignedAttrs?.attributes.find(({ type }) => type === '1.2.840.113549.1.9.16.2.14')?.values[0]).pipe(
                                    Option.map((schema) => examine(engine, { cms: new engine.SignedData({ schema: new engine.ContentInfo({ schema }).content }), data: imprinted.valueBlock.valueHexView.slice().buffer, subject: `${subject} timestamp token` })),
                                ),
                            ),
                        catch: PdfError.from({ _tag: 'Malformed' }, `${subject} timestamp token`),
                    }).pipe(Effect.flatMap(Effect.transposeOption), Effect.map(Option.flatMap(Struct.get('signedAt')))),
                }[stamp];
                const validation = new engine.CertificateChainValidationEngine({
                    trustedCerts: anchors,
                    certs: Array.append(
                        [...(cms.certificates ?? []).filter((held) => held instanceof engine.Certificate), ...stored].filter((candidate) => engine.checkCA(candidate, signer) !== null),
                        signer,
                    ),
                    ...Record.getSomes({ checkDate: signedAt }),
                });
                const trusted = anchors.some((anchor) => anchor.issuer.isEqual(signer.issuer) && anchor.serialNumber.isEqual(signer.serialNumber)) || (yield* Effect.tryPromise({ try: () => validation.verify(), catch: PdfError.from(PKIJS, 'certificate chain') })).result;
                return {
                    field,
                    intact: signature.intact && start === 0 && CONTENTS.test(text.slice(start + first, resume)),
                    signer: signer.subject.typesAndValues
                        .toReversed()
                        .map(({ type, value }) =>
                            Option.match(Record.get(SHORT_NAMES, type), {
                                onNone: () => `${type}=#${Hex.encode(new Uint8Array(value.toBER()))}`,
                                onSome: (short) => `${short}=${value.valueBlock.value.replaceAll(RESERVED, String.raw`\$&`)}`,
                            }),
                        )
                        .join(','),
                    signedAt: Option.map(signedAt, DateTime.fromDateUnsafe),
                    chain: trusted ? ('Trusted' as const) : yield* rooted(validation, signer),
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
