import type { ArchivalDataOptions, PDF, SignOptions, SignResult, SubFilter, TimestampAuthority, TimestampOptions, ValidationDataOptions } from '@libpdf/core';
import { Array, Bytes, DateTime, Effect, Equal, Equivalence, HashSet, Option, Order, Record, Schema, Struct } from 'effect';
import { Hex } from 'effect/encoding';
import type { PDFObject } from 'mupdf';
import type { Certificate, SignedData } from 'pkijs';
import { PdfDocument } from '#/document';
import { Libpdf } from '#/engines/libpdf';
import { PdfError } from '#/errors';
import { PdfObject } from '#/object';

// --- [VALUES] --------------------------------------------------------------------------

const TIMESTAMP_PLACES = { 'adbe.x509.rsa_sha1': undefined, 'adbe.pkcs7.sha1': undefined, 'adbe.pkcs7.detached': 'attribute', 'ETSI.CAdES.detached': 'attribute', 'ETSI.RFC3161': 'contents' } as const satisfies Record<string, string | undefined> & Record<SubFilter, string>;
const PERMISSIONS = [1, 2, 3] as const satisfies readonly NonNullable<SignOptions['certification']>['permissions'][];
const DOC_MDP = { method: 'DocMDP', permissions: 2 } as const;
const SHORT_NAMES: Readonly<Record<string, string>> = { '2.5.4.3': 'CN', '2.5.4.7': 'L', '2.5.4.8': 'ST', '2.5.4.10': 'O', '2.5.4.11': 'OU', '2.5.4.6': 'C', '2.5.4.9': 'STREET', '0.9.2342.19200300.100.1.25': 'DC', '0.9.2342.19200300.100.1.1': 'UID' };
const RESERVED = /["+,;<>\\]|^[ #]| $/gv;
const CONTENTS = /^<[\s\da-f]*>$/iv;
const END_OF_FILE = /%%EOF(?:\r\n|\r|\n)?/gv;
const CHAINS = { Trusted: 0, Incomplete: -1, Revoked: 12 } as const;
const PKIJS = { _tag: 'Failed', engine: 'pkijs' } as const satisfies PdfError['reason'];

// --- [TYPES] ---------------------------------------------------------------------------

type Authority = TimestampAuthority | URL;

const Revision = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));

const Dictionary = Schema.Struct({ subFilter: Schema.Literals(Struct.keys(TIMESTAMP_PLACES)), byteRange: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural, Schema.Natural]), contents: Schema.Uint8Array, certification: Schema.Option(Schema.Literals(PERMISSIONS)) });

const Field = Schema.TaggedUnion({ Unsigned: { field: Schema.String }, Signed: { field: Schema.String, ...Struct.omit(Dictionary.fields, ['contents']), revision: Revision } });

const History = Schema.TaggedUnion({ Valid: {}, Violated: { revision: Revision } });

const Chain = Schema.Literals([...Struct.keys(CHAINS), 'Untrusted']);

const Verification = Schema.Struct({
    history: History,
    signatures: Schema.Array(
        Schema.Struct({
            field: Schema.String,
            intact: Schema.Boolean,
            signer: Schema.String,
            timestamp: Schema.Option(Schema.Struct({ time: Schema.DateTimeUtc, chain: Chain })),
            chain: Chain,
            revision: Schema.Struct({ signed: Revision, total: Revision }),
            laterRevisions: Schema.Array(Schema.Literals(['ValidationData', 'Signature', 'Modification'])),
        }),
    ),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeDictionary = Schema.decodeUnknownEffect(Dictionary);

const pkijs = Effect.tryPromise({ try: () => import('pkijs'), catch: PdfError.from({ _tag: 'Unavailable' }, 'pkijs') });

const listTerminals = (node: PDFObject, parents: readonly string[] = [], ancestors: HashSet.HashSet<number> = HashSet.empty()): readonly { readonly field: string; readonly node: PDFObject }[] => {
    const path = [...parents, ...Option.toArray(PdfObject.text(node.get('T')))];
    const visited = node.isIndirect() ? HashSet.add(ancestors, node.asIndirect()) : ancestors;
    return Array.match(
        PdfObject.elements(node.get('Kids')).filter((kid) => (!kid.isIndirect() || !HashSet.has(visited, kid.asIndirect())) && kid.get('T').isString()),
        { onEmpty: () => [{ field: path.join('.'), node }], onNonEmpty: (kids) => kids.flatMap((kid) => listTerminals(kid, path, visited)) },
    );
};

const countRevisions = (document: PdfDocument) => document.use('revisions', (pdf) => pdf.countVersions());

const withPassword = ({ password }: PdfDocument) => (password === undefined ? {} : { password });

const openRevision = Effect.fnUntraced(function* (whole: PdfDocument, bytes: Uint8Array, end: number) {
    const document = yield* PdfDocument.open(bytes.subarray(0, end), withPassword(whole));
    return { end, document, version: yield* countRevisions(document) };
});

const readFields = Effect.fnUntraced(function* (document: PdfDocument, bytes: Uint8Array) {
    const read = yield* document.use('signature fields', (pdf) =>
        PdfObject.elements(pdf.getTrailer().get('Root', 'AcroForm', 'Fields'))
            .flatMap((root) => listTerminals(root))
            .filter(({ node }) => node.getInheritable('FT').asName() === 'Sig')
            .map(({ field, node }) => ({
                field,
                signature: Option.map(
                    Option.liftPredicate(node.getInheritable('V'), (value) => value.isDictionary()),
                    (signature) => ({
                        subFilter: signature.get('SubFilter').asName(),
                        byteRange: PdfObject.elements(signature.get('ByteRange')).map((entry) => (entry.isInteger() ? entry.asNumber() : undefined)),
                        contents: signature.get('Contents').asByteString(),
                        certification: Option.map(
                            Array.findFirst(PdfObject.elements(signature.get('Reference')), (reference) => reference.get('TransformMethod').asName() === DOC_MDP.method),
                            (reference) => PdfObject.present(reference.get('TransformParams', 'P')).pipe(Option.match({ onNone: () => DOC_MDP.permissions, onSome: (permissions) => permissions.asNumber() })),
                        ),
                    }),
                ),
            })),
    );
    const fields = yield* Effect.forEach(read, ({ field, signature }) =>
        signature.pipe(
            Option.map((raw) =>
                decodeDictionary(raw).pipe(
                    Effect.mapError(PdfError.from({ _tag: 'Malformed' }, `signature field ${field}`)),
                    Effect.flatMap((dictionary) => Effect.map(openRevision(document, bytes, dictionary.byteRange[2] + dictionary.byteRange[3]), (revision) => ({ field, ...dictionary, revision }))),
                ),
            ),
            Effect.transposeOption,
            Effect.map((dictionary) => ({ field, signature: dictionary })),
        ),
    );
    return { fields, signed: Array.getSomes(Array.map(fields, ({ signature }) => signature)) };
});

const verifySigner = (engine: Effect.Success<typeof pkijs>, { cms, data, subject }: { readonly cms: SignedData; readonly data: ArrayBuffer; readonly subject: string }) =>
    Effect.tryPromise({ try: () => cms.verify({ signer: 0, data, extendedMode: true }), catch: (cause) => (cause instanceof engine.SignedDataVerifyError ? cause : PdfError.of(PKIJS, subject, cause)) }).pipe(
        Effect.catchIf((failure) => failure instanceof engine.SignedDataVerifyError, Effect.succeed),
        Effect.map(({ signatureVerified, signerCertificate, date }) => ({ cms, intact: signatureVerified === true, certificate: Option.fromNullishOr(signerCertificate), signedAt: signatureVerified === true ? Option.fromUndefinedOr(date) : Option.none() })),
    );

const readObjects = (document: PdfDocument) =>
    document.use('revision contents', (pdf, _, own) => {
        const root = pdf.getTrailer().get('Root');
        const store = root.get('DSS');
        return {
            catalog: Record.fromEntries(PdfObject.entries(root).flatMap(([key, value]) => (key === 'DSS' ? [] : [[key, value.toString()]]))),
            store: store.toString(),
            validation: new Set([store, ...PdfObject.entries(store).map(([, value]) => value)].map((object) => object.asIndirect())),
            objects: Array.makeBy(pdf.countObjects() - 1, (index) => {
                const object = pdf.newIndirect(index + 1);
                return PdfObject.isSame(object, root) ? { text: '', bytes: new Uint8Array() } : { text: object.resolve().toString(), bytes: object.isStream() ? own(object.readRawStream()).asUint8Array().slice() : new Uint8Array() };
            }),
        };
    });

const isSameObject = Equivalence.Struct({ text: Equivalence.String, bytes: Bytes.Equivalence });

const writeWith = Effect.fnUntraced(function* (document: PdfDocument, subject: string, run: (target: PDF, library: Effect.Success<typeof Libpdf.library>, authority: (source: Authority) => TimestampAuthority) => Promise<Pick<SignResult, 'bytes' | 'warnings'>>) {
    const [library, target] = yield* Effect.all([Libpdf.library, Libpdf.load(document)]);
    const authority = (source: Authority) => (source instanceof URL ? new library.HttpTimestampAuthority(source.href) : source);
    const { bytes, warnings } = yield* Effect.tryPromise({ try: () => run(target, library, authority), catch: (cause) => PdfError.of(cause instanceof library.TimestampError ? { _tag: 'Unavailable' } : { _tag: 'Failed', engine: 'libpdf' }, subject, cause) });
    yield* Effect.forEach(warnings, ({ code, message }) => Effect.logWarning(message).pipe(Effect.annotateLogs({ code, subject })), { discard: true });
    return yield* PdfDocument.open(bytes, withPassword(document));
});

const Signature = Object.assign(Field, {
    Verification,
    list: Effect.fn('Signature.list')(function* (document: PdfDocument) {
        const { fields } = yield* readFields(document, yield* document.bytes);
        return fields.map(({ field, signature }) => Option.match(signature, { onNone: () => Field.cases.Unsigned.make({ field }), onSome: ({ contents: _, revision, ...dictionary }) => Field.cases.Signed.make({ ...dictionary, revision: revision.version }) }));
    }, Effect.scoped),
    sign: Effect.fn('Signature.sign')((document: PdfDocument, { signer, timestampAuthority, ...options }: Omit<SignOptions, 'signer' | 'timestampAuthority'> & { readonly signer: SignOptions['signer'] | { readonly p12: Uint8Array; readonly password: string }; readonly timestampAuthority?: Authority }) =>
        writeWith(document, 'signature', (target, { P12Signer }, authority) =>
            Promise.resolve('p12' in signer ? P12Signer.create(signer.p12, signer.password, { buildChain: true }) : signer).then((keySigner) => target.sign({ ...options, signer: keySigner, ...(timestampAuthority !== undefined && { timestampAuthority: authority(timestampAuthority) }) })),
        ),
    ),
    timestamp: Effect.fn('Signature.timestamp')((document: PdfDocument, { timestampAuthority, ...options }: Omit<TimestampOptions, 'timestampAuthority'> & { readonly timestampAuthority: Authority }) =>
        writeWith(document, 'document timestamp', (target, _, authority) => target.addTimestamp({ ...options, timestampAuthority: authority(timestampAuthority) })),
    ),
    addArchivalData: Effect.fn('Signature.addArchivalData')((document: PdfDocument, { timestampAuthority, ...options }: Omit<ArchivalDataOptions, 'timestampAuthority'> & { readonly timestampAuthority: Authority }) =>
        writeWith(document, 'archival data', (target, _, authority) => target.addArchivalData({ ...options, timestampAuthority: authority(timestampAuthority) })),
    ),
    addValidationData: Effect.fn('Signature.addValidationData')((document: PdfDocument, options?: ValidationDataOptions) => writeWith(document, 'validation data', (target) => target.addValidationData(options))),
    verify: Effect.fn('Signature.verify')(function* (document: PdfDocument, trust: { readonly anchors: readonly Uint8Array[] }) {
        const bytes = yield* document.bytes;
        const engine = yield* pkijs;
        const { signed } = yield* readFields(document, bytes);
        const total = yield* countRevisions(document);
        const text = new TextDecoder('latin1').decode(bytes);
        const decodeAll = <A>(subject: string, read: (raw: Uint8Array<ArrayBuffer>) => A) => Effect.forEach((raw: Uint8Array) => Effect.try({ try: () => read(raw.slice()), catch: PdfError.from({ _tag: 'Malformed' }, subject) }));
        const certificates = (subject: string) => decodeAll(subject, (raw) => engine.Certificate.fromBER(raw));
        const anchors = yield* certificates('trust anchor')(trust.anchors);
        const store = yield* document.use('document security store', (pdf, _, own) => Record.map({ certs: 'Certs', crls: 'CRLs', ocsps: 'OCSPs' }, (key) => PdfObject.elements(pdf.getTrailer().get('Root', 'DSS', key)).map((stream) => own(stream.readStream()).asUint8Array().slice())));
        const { certs, ...revocation } = yield* Effect.all({
            certs: certificates('document security store certificate')(store.certs),
            crls: decodeAll('document security store revocation list', (raw) => engine.CertificateRevocationList.fromBER(raw))(store.crls),
            ocsps: decodeAll('document security store revocation answer', (raw) => Array.fromNullishOr(engine.OCSPResponse.fromBER(raw).responseBytes).map(({ response }) => engine.BasicOCSPResponse.fromBER(response.valueBlock.valueHexView.slice())))(store.ocsps).pipe(Effect.map(Array.flatten)),
        });
        const lastRevision = { end: bytes.length, document, version: total };
        const signedRevisions = signed.map(Struct.get('revision'));
        const earliest = Array.match(signedRevisions, { onEmpty: () => lastRevision, onNonEmpty: (revisions) => Array.min(revisions, Order.Struct({ version: Order.Number })) });
        const ends = HashSet.fromIterable(signedRevisions.map(Struct.get('end')));
        const laterRevisions = yield* Effect.forEach(
            text
                .matchAll(END_OF_FILE)
                .map((match) => match.index + match[0].length)
                .filter((end) => end > earliest.end && end < bytes.length && !HashSet.has(ends, end)),
            (end) => openRevision(document, bytes, end),
        );
        const revisions = new Map([...signedRevisions, ...laterRevisions, lastRevision].map((revision) => [revision.version, revision.document]));
        const signing = HashSet.fromIterable(signedRevisions.map(Struct.get('version')));
        const kinds = yield* Effect.forEach(
            Array.allocate(total - earliest.version)
                .keys()
                .map((offset) => earliest.version + offset + 1),
            (version) =>
                HashSet.has(signing, version)
                    ? Effect.succeed('Signature' as const)
                    : Option.match(Option.all([Option.fromUndefinedOr(revisions.get(version - 1)), Option.fromUndefinedOr(revisions.get(version))]), {
                          onNone: () => Effect.succeed('Modification' as const),
                          onSome: ([before, after]) =>
                              Effect.map(Effect.all([readObjects(before), readObjects(after)]), ([prior, next]) => {
                                  const changedObjects = prior.objects.flatMap((object, index) => (Array.get(next.objects, index).pipe(Option.exists((counterpart) => isSameObject(object, counterpart))) ? [] : [index + 1]));
                                  const isValidation = Equal.equals(prior.catalog, next.catalog) && changedObjects.every((number) => prior.validation.has(number));
                                  return isValidation ? ('ValidationData' as const) : ('Modification' as const);
                              }),
                      }),
        );
        const validateChain = Effect.fnUntraced(function* (cms: SignedData, signer: Certificate, checkDate: Option.Option<Date>) {
            const validated = (values: Partial<typeof revocation>) =>
                Effect.tryPromise({
                    try: () =>
                        new engine.CertificateChainValidationEngine({
                            trustedCerts: anchors,
                            certs: Array.append(
                                [...(cms.certificates ?? []).filter((carried) => carried instanceof engine.Certificate), ...certs].filter((candidate) => engine.checkCA(candidate, signer) !== null),
                                signer,
                            ),
                            ...values,
                            ...Record.getSomes({ checkDate }),
                        }).verify(),
                    catch: PdfError.from(PKIJS, 'certificate chain'),
                });
            const { resultCode } = yield* validated(revocation).pipe(
                Effect.filterOrElse(
                    (result) => ![engine.ChainValidationCode.noRevocation].includes(result.resultCode),
                    () => validated({}),
                ),
            );
            return anchors.some((anchor) => Bytes.Equivalence(anchor.tbsView, signer.tbsView)) ? ('Trusted' as const) : (Struct.keys(CHAINS).find((name) => CHAINS[name] === resultCode) ?? ('Untrusted' as const));
        });
        const signatures = yield* Effect.forEach(
            signed,
            Effect.fnUntraced(function* ({ field, subFilter, byteRange: [start, first, resume, second], contents, revision: { version } }) {
                const subject = `signature field ${field}`;
                const timestampPlace = yield* Effect.fromOption(Option.fromUndefinedOr(TIMESTAMP_PLACES[subFilter]), () => PdfError.of({ _tag: 'Unsupported', engine: 'pkijs' }, `${subject} ${subFilter}`));
                const cms = yield* Effect.try({ try: () => new engine.SignedData({ schema: engine.ContentInfo.fromBER(contents.slice()).content }), catch: PdfError.from({ _tag: 'Malformed' }, subject) });
                const data = Bytes.concat([bytes.subarray(start, start + first), bytes.subarray(resume, resume + second)]).buffer;
                const signature = yield* verifySigner(engine, { cms, data, subject });
                const signer = yield* Effect.fromOption(signature.certificate, () => PdfError.of({ _tag: 'Malformed' }, `${subject} signer certificate`));
                const token =
                    timestampPlace === 'contents'
                        ? Option.some(signature)
                        : yield* Effect.try({
                              try: () =>
                                  Option.flatMap(Array.head(cms.signerInfos), ({ signature: imprinted, unsignedAttrs }) =>
                                      Option.fromNullishOr<unknown>(unsignedAttrs?.attributes.find(({ type }) => type === '1.2.840.113549.1.9.16.2.14')?.values[0]).pipe(
                                          Option.map((schema) => verifySigner(engine, { cms: new engine.SignedData({ schema: new engine.ContentInfo({ schema }).content }), data: imprinted.valueBlock.valueHexView.slice().buffer, subject: `${subject} timestamp token` })),
                                      ),
                                  ),
                              catch: PdfError.from({ _tag: 'Malformed' }, `${subject} timestamp token`),
                          }).pipe(Effect.flatMap(Effect.transposeOption));
                const timestamp = yield* token.pipe(
                    Option.flatMap(({ signedAt, certificate, cms: signedData }) => Option.map(signedAt, (time) => Effect.map(Option.match(certificate, { onNone: () => Effect.succeed('Incomplete' as const), onSome: (authority) => validateChain(signedData, authority, signedAt) }), (chain) => ({ time, chain })))),
                    Effect.transposeOption,
                );
                return {
                    field,
                    intact: signature.intact && start === 0 && CONTENTS.test(text.slice(start + first, resume)),
                    signer: signer.subject.typesAndValues
                        .toReversed()
                        .map(({ type, value }) => Option.match(Record.get(SHORT_NAMES, type), { onNone: () => `${type}=#${Hex.encode(new Uint8Array(value.toBER()))}`, onSome: (short) => `${short}=${value.valueBlock.value.replaceAll(RESERVED, String.raw`\$&`)}` }))
                        .join(','),
                    timestamp: Option.map(timestamp, Struct.evolve({ time: DateTime.fromDateUnsafe })),
                    chain: yield* validateChain(
                        cms,
                        signer,
                        timestamp.pipe(
                            Option.filter(({ chain }) => chain === 'Trusted'),
                            Option.map(Struct.get('time')),
                        ),
                    ),
                    revision: { signed: version, total },
                    laterRevisions: kinds.slice(version - earliest.version),
                };
            }),
        );
        const violationCount = yield* document.use('change history', (pdf) => pdf.validateChangeHistory());
        return Verification.make({ history: violationCount === 0 ? History.cases.Valid.make({}) : History.cases.Violated.make({ revision: total - violationCount + 1 }), signatures });
    }, Effect.scoped),
    signedRevision: Effect.fn('Signature.signedRevision')(function* (document: PdfDocument, field: string) {
        const bytes = yield* document.bytes;
        const { signed } = yield* readFields(document, bytes);
        const { revision } = yield* Effect.fromOption(
            Array.findFirst(signed, (signature) => signature.field === field),
            () => PdfError.of({ _tag: 'Missing' }, `signature field ${field}`),
        );
        return bytes.slice(0, revision.end);
    }, Effect.scoped),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Signature };
