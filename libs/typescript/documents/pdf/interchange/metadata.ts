import { Locale } from '@rasm/intl/locale';
import { Array, Boolean, DateTime, Effect, Optic, Option, pipe, Predicate, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import type { PDFDocument } from 'mupdf';
import { Standard } from '#/conformance/standard';
import { PdfDocument } from '#/document';
import { PdfError } from '#/errors';
import { PdfObject } from '#/object';

// --- [VALUES] --------------------------------------------------------------------------

const NAMESPACES = {
    rdf: 'http://www.w3.org/1999/02/22-rdf-syntax-ns#',
    dc: 'http://purl.org/dc/elements/1.1/',
    xmp: 'http://ns.adobe.com/xap/1.0/',
    pdf: 'http://ns.adobe.com/pdf/1.3/',
    pdfaExtension: 'http://www.aiim.org/pdfa/ns/extension/',
    pdfaSchema: 'http://www.aiim.org/pdfa/ns/schema#',
    pdfaProperty: 'http://www.aiim.org/pdfa/ns/property#',
} as const;
const EMPTY_PACKET = new TextEncoder().encode(`<?xpacket begin="\uFEFF" id="W5M0MpCehiHzreSzNTczkc9d"?><x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="${NAMESPACES.rdf}"/></x:xmpmeta><?xpacket end="w"?>`);
const CONTAINERS = { Alt: { 'xml:lang': 'x-default' }, Seq: {}, Bag: {} } as const satisfies Record<string, Record.ReadonlyRecord<string, string>>;
const ENTRIES = { Text: { read: PdfObject.text, write: (document: PDFDocument, value: string) => document.newString(value) }, Name: { read: PdfObject.name, write: (document: PDFDocument, value: string) => document.newName(value) } } as const;
const FIELDS = {
    Title: { prefix: 'dc', name: 'title', container: Option.some('Alt'), entry: 'Text' },
    Author: { prefix: 'dc', name: 'creator', container: Option.some('Seq'), entry: 'Text' },
    Subject: { prefix: 'dc', name: 'description', container: Option.some('Alt'), entry: 'Text' },
    Keywords: { prefix: 'pdf', name: 'Keywords', container: Option.none(), entry: 'Text' },
    Creator: { prefix: 'xmp', name: 'CreatorTool', container: Option.none(), entry: 'Text' },
    Producer: { prefix: 'pdf', name: 'Producer', container: Option.none(), entry: 'Text' },
    CreationDate: { prefix: 'xmp', name: 'CreateDate', container: Option.none(), entry: 'Text' },
    ModDate: { prefix: 'xmp', name: 'ModifyDate', container: Option.none(), entry: 'Text' },
    Trapped: { prefix: 'pdf', name: 'Trapped', container: Option.none(), entry: 'Name' },
} as const satisfies Record<keyof typeof Info.Type, { readonly prefix: keyof typeof NAMESPACES; readonly name: string; readonly container: Option.Option<keyof typeof CONTAINERS>; readonly entry: keyof typeof ENTRIES }>;

// --- [TYPES] ---------------------------------------------------------------------------

const Trapped = Schema.Literals(['True', 'False', 'Unknown']).pipe(Schema.optionalKey);

const infoFields = <D extends Schema.Codec<DateTime.Utc, unknown>>(date: D) => ({ ...Struct.Record(['Title', 'Author', 'Subject', 'Keywords', 'Creator', 'Producer'], Schema.optionalKey(Schema.String)), ...Struct.Record(['CreationDate', 'ModDate'], Schema.optionalKey(date)), Trapped });

const Info = Schema.DateTimeUtc.pipe(infoFields, Schema.Struct);

const Entries = PdfObject.Date.pipe(infoFields, Schema.Struct);
const Statements = Standard.Timestamp.pipe(infoFields, Schema.Struct);

const OutputIntent = Schema.Struct({ subtype: Schema.String, condition: Schema.Option(Schema.String), identifier: Schema.Option(Schema.String), registry: Schema.Option(Schema.String), info: Schema.Option(Schema.String), profile: Schema.Option(Schema.Struct({ components: Schema.Int })) });

const Changes = Schema.Struct({ info: Schema.optionalKey(Info), language: Schema.optionalKey(Locale), claims: Standard.pipe(Schema.Array, Schema.optionalKey), displayTitle: Schema.optionalKey(Schema.Boolean) });

class Metadata extends Schema.Class<Metadata, { readonly brand: unique symbol }>('Metadata')({
    info: Info,
    language: Schema.Option(Locale),
    version: Schema.Finite,
    claims: Schema.Array(Standard),
    displayTitle: Schema.Boolean,
    outputIntents: Schema.Array(OutputIntent),
    encryption: Schema.Option(Schema.String),
    permissions: Schema.ReadonlySet(PdfDocument.Permission),
    repaired: Schema.Boolean,
    revisions: Schema.Int,
    pageCount: Schema.Int,
}) {
    static readonly Info = Info;
    static readonly Changes = Changes;

    static readonly read = Effect.fn('Metadata.read')(function* (document: PdfDocument) {
        const { described, info } = yield* readBoth(document);
        const facts = yield* document.use('metadata', (pdf) => {
            const catalog = pdf.getTrailer().get('Root');
            return {
                version: pdf.getVersion() / 10,
                language: Option.flatMap(
                    PdfObject.text(catalog.get('Lang')),
                    Option.liftThrowable((tag: string) => new Intl.Locale(tag)),
                ),
                displayTitle: catalog.get('ViewerPreferences', 'DisplayDocTitle').asBoolean(),
                outputIntents: PdfObject.elements(catalog.get('OutputIntents')).flatMap((intent) =>
                    Option.toArray(PdfObject.name(intent.get('S'))).map((subtype) => ({
                        subtype,
                        ...Record.map({ condition: 'OutputCondition', identifier: 'OutputConditionIdentifier', registry: 'RegistryName', info: 'Info' }, (key) => PdfObject.text(intent.get(key))),
                        profile: intent.get('DestOutputProfile').isStream() ? Option.some({ components: intent.get('DestOutputProfile', 'N').asNumber() }) : Option.none(),
                    })),
                ),
                encryption: pdf.getTrailer().get('Encrypt').isNull() ? Option.none() : Option.fromUndefinedOr(pdf.getMetaData('encryption')),
                permissions: new Set(PdfDocument.Permission.literals.filter((permission) => pdf.hasPermission(permission))),
                repaired: pdf.wasRepaired(),
                revisions: pdf.countVersions(),
                pageCount: pdf.countPages(),
            };
        });
        return Metadata.make({ ...facts, info, claims: identifications(described).map(({ standard }) => standard) });
    });

    static readonly write = Effect.fn('Metadata.write')(function* (document: PdfDocument, { info, language, claims, displayTitle }: typeof Changes.Type) {
        const writeProperties = Effect.fnUntraced(function* (changes: typeof Info.Type) {
            const { packet, size, described, info: stored } = yield* readBoth(document);
            const claimTime = yield* Option.match(Option.firstSomeOf([Option.fromUndefinedOr(changes.ModDate), Option.fromUndefinedOr(stored.ModDate)]), { onNone: () => DateTime.now, onSome: Effect.succeed });
            const entries = yield* encodeEntries(changes).pipe(Effect.orDie);
            const statements = yield* encodeStatements(changes).pipe(Effect.orDie);
            const withdrawnClaims = (claims === undefined ? [] : identifications(described)).map((identification) => ({ ...identification, mirror: isInInfoDictionary(identification.standard) }));
            const newClaims = (claims ?? []).map((standard) => ({ claim: Standard.claim(standard, claimTime), mirror: isInInfoDictionary(standard) }));
            const replacedNamespaces = new Set([...withdrawnClaims.map(({ namespace }) => namespace), ...newClaims.map(({ claim }) => claim.namespace)]);
            yield* document.use('document information', (pdf) => {
                withdrawnClaims
                    .filter(({ mirror }) => mirror)
                    .forEach(({ properties }) => {
                        Record.keys(properties).forEach((key) => {
                            pdf.getTrailer().get('Info').delete(key);
                        });
                    });
                const infoEntries = [...rows(entries).map(({ key, value, field }) => [key, ENTRIES[field.entry].write(pdf, value)] as const), ...newClaims.filter(({ mirror }) => mirror).flatMap(({ claim }) => Record.toEntries(claim.properties).map(([key, value]) => [key, pdf.newString(value)] as const))];
                if (infoEntries.length > 0) {
                    const dictionary = Option.getOrElse(PdfObject.present(pdf.getTrailer().get('Info')), () => pdf.addObject({}));
                    infoEntries.forEach(([key, value]) => {
                        dictionary.put(key, value);
                    });
                    pdf.getTrailer().put('Info', dictionary);
                }
            });
            const { prolog, root, epilog } = yield* Option.match(packet, { onNone: () => decodePacket(EMPTY_PACKET), onSome: Effect.succeed });
            const { optic, rdf } = yield* Effect.fromOption(findRdf(root), () => PdfError.of({ _tag: 'Malformed' }, 'XMP metadata'));
            const prepared = Array.match(Optic.getAll(rdf, DESCRIPTIONS), {
                onEmpty: () => {
                    const { prefix, declarations } = binding(bindings(rdf.namespaces), NAMESPACES.rdf, 'rdf');
                    const description = declareNamespaces({ name: `${prefix}:Description`, namespace: NAMESPACES.rdf, localName: 'Description', attributes: { [`${prefix}:about`]: '' }, children: [], namespaces: rdf.namespaces }, declarations);
                    return { rdf: { ...rdf, children: [...rdf.children, description] }, described: Array.of(description) };
                },
                onNonEmpty: (descriptions) => ({ rdf, described: descriptions }),
            });
            const schemas = Option.fromUndefinedOr(claims).pipe(
                Option.map((standards) => ({
                    added: Standard.extensionSchemas(standards),
                    foreign: prepared.described
                        .flatMap(Xml.children(qualified(NAMESPACES.pdfaExtension, 'schemas')))
                        .flatMap(Xml.children(qualified(NAMESPACES.rdf, 'Bag')))
                        .flatMap(Xml.children(qualified(NAMESPACES.rdf, 'li')))
                        .filter((item) =>
                            [item, ...Xml.children(item, qualified(NAMESPACES.rdf, 'Description'))].every((resource) =>
                                Xml.attribute(resource, NAMESPACES.pdfaSchema, 'namespaceURI').pipe(
                                    Option.orElse(() => Option.map(Xml.child(resource, qualified(NAMESPACES.pdfaSchema, 'namespaceURI')), Xml.text)),
                                    Option.exists((uri) => replacedNamespaces.has(uri)),
                                    Boolean.not,
                                ),
                            ),
                        ),
                })),
            );
            const editedDescriptions = [
                ...rows(statements).map(({ value, field }) => ({
                    namespace: NAMESPACES[field.prefix],
                    prefix: field.prefix,
                    name: field.name,
                    value: Option.match(field.container, { onNone: () => value, onSome: (kind) => ({ kind, items: (bound: string, namespaces: Xml.Namespaces | undefined) => [{ name: `${bound}:li`, namespace: NAMESPACES.rdf, localName: 'li', attributes: CONTAINERS[kind], namespaces, children: [value] }] }) }),
                })),
                ...newClaims.flatMap(({ claim }) => Record.toEntries(claim.properties).map(([name, value]) => ({ namespace: claim.namespace, prefix: claim.prefix, name, value }))),
                ...Option.toArray(schemas)
                    .filter(({ added, foreign }) => added.length + foreign.length > 0)
                    .map(({ added, foreign }) => ({
                        namespace: NAMESPACES.pdfaExtension,
                        prefix: 'pdfaExtension',
                        name: 'schemas',
                        value: {
                            kind: 'Bag' as const,
                            items: (bound: string, namespaces: Xml.Namespaces | undefined) => [
                                ...added.map(({ property, ...fields }) => declareNamespaces(resourceItem(bound, 'pdfaSchema', { ...fields, property: property.map((field) => resourceItem(bound, 'pdfaProperty', field)) }), Struct.pick(NAMESPACES, ['pdfaSchema', 'pdfaProperty']))),
                                ...foreign.map(rebindNamespaces(namespaces)),
                            ],
                        },
                    })),
            ].reduce(
                (
                    descriptions: Array.NonEmptyReadonlyArray<Xml.Element>,
                    { namespace, prefix, name, value }: { readonly namespace: string; readonly prefix: string; readonly name: string; readonly value: string | { readonly kind: keyof typeof CONTAINERS; readonly items: (bound: string, namespaces: Xml.Namespaces | undefined) => readonly Xml.Element[] } },
                ) => {
                    const head = Array.headNonEmpty(descriptions);
                    const scope = bindings(head.namespaces);
                    const property = binding(scope, namespace, prefix);
                    const list = binding({ ...scope, ...property.declarations }, NAMESPACES.rdf, 'rdf');
                    const [free, conflicts] = Record.partition({ ...property.declarations, ...list.declarations }, (uri, key) => (Record.has(scope, key) ? Result.fail(uri) : Result.succeed(uri)));
                    const headWithNamespaces = declareNamespaces(head, free);
                    const shell = declareNamespaces({ name: `${property.prefix}:${name}`, namespace, localName: name, attributes: {}, children: [], namespaces: headWithNamespaces.namespaces }, conflicts);
                    const values = Predicate.isString(value)
                        ? [value]
                        : [
                              {
                                  name: `${list.prefix}:${value.kind}`,
                                  namespace: NAMESPACES.rdf,
                                  localName: value.kind,
                                  attributes: {},
                                  namespaces: shell.namespaces,
                                  children: [
                                      ...value.items(list.prefix, shell.namespaces),
                                      ...descriptions
                                          .flatMap(Xml.children(qualified(namespace, name)))
                                          .flatMap(containers)
                                          .flatMap(Xml.children(qualified(NAMESPACES.rdf, 'li')))
                                          .filter(Predicate.not(hasAttributes(CONTAINERS[value.kind])))
                                          .map(rebindNamespaces(shell.namespaces)),
                                  ],
                              },
                          ];
                    return pipe(
                        descriptions,
                        Array.setHeadNonEmpty(headWithNamespaces),
                        Array.map(withoutProperties((item) => item.namespace === namespace && item.localName === name)),
                        Array.modifyHeadNonEmpty((first) => ({ ...first, children: [...first.children, { ...shell, children: values }] })),
                    );
                },
                Array.map(
                    prepared.described,
                    withoutProperties(({ namespace, localName }) => withdrawnClaims.some((identification) => identification.namespace === namespace) || (Option.isSome(schemas) && namespace === NAMESPACES.pdfaExtension && localName === 'schemas')),
                ),
            );
            const events = [...prolog, ...Xml.toEvents(optic.replace(DESCRIPTIONS.replace(editedDescriptions, prepared.rdf), root))];
            const compact = yield* encodeXmp([...events, ...epilog]);
            const padding = Math.max(0, size - compact.byteLength);
            const bytes = padding > 0 ? yield* encodeXmp([...events, { _tag: 'Text', text: ' '.repeat(padding) }, ...epilog]) : compact;
            yield* document.use('XMP metadata', (pdf) => {
                const catalog = pdf.getTrailer().get('Root');
                Option.match(
                    Option.liftPredicate(catalog.get('Metadata'), (stream) => stream.isStream()),
                    {
                        onSome: (stream) => {
                            stream.writeStream(bytes);
                        },
                        onNone: () => {
                            catalog.put('Metadata', pdf.addStream(bytes, { Type: 'Metadata', Subtype: 'XML' }));
                        },
                    },
                );
            });
        });
        yield* document.use('document properties', (pdf) => {
            const catalog = pdf.getTrailer().get('Root');
            PdfObject.put(catalog, language === undefined ? {} : { Lang: pdf.newString(language.toString()) });
            Array.fromNullishOr(displayTitle).forEach((isShown) => {
                PdfObject.dictionary(catalog, 'ViewerPreferences').put('DisplayDocTitle', isShown);
            });
        });
        yield* info === undefined && claims === undefined ? Effect.void : writeProperties(info ?? {});
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const MALFORMED = PdfError.from({ _tag: 'Malformed' }, 'XMP metadata');

const encodeXmp = (events: readonly Xml.Event[]) => Stream.fromIterable(events).pipe(Stream.pipeThroughChannel(Xml.encode()), Stream.mkUint8Array, Effect.mapError(MALFORMED));

const encodeEntries = Schema.encodeEffect(Entries);
const encodeStatements = Schema.encodeEffect(Statements);

const isInInfoDictionary = (standard: Standard) => ({ A: false, X: true, UA: false, E: true, VT: false } as const satisfies Record<(typeof Standard.attributes)[typeof standard]['family'], boolean>)[Standard.attributes[standard].family];

const decodeValid = (codec: typeof Entries, raw: Record.ReadonlyRecord<string, string>) => Schema.decodeEffect(codec)(Record.filter(raw, (value, key) => Option.isSome(Schema.decodeOption(codec)({ [key]: value })))).pipe(Effect.orDie);

const rows = (encoded: Partial<Record<keyof typeof FIELDS, string>>) =>
    Struct.keys(FIELDS).flatMap((key) =>
        Option.fromUndefinedOr(encoded[key]).pipe(
            Option.map((value) => ({ value, field: FIELDS[key], key })),
            Option.toArray,
        ),
    );

const qualified = (namespace: string, localName: string) => `{${namespace}}${localName}`;

const isRdf =
    (localName: string) =>
    (node: Xml.Element | string): node is Xml.Element =>
        !Predicate.isString(node) && node.namespace === NAMESPACES.rdf && node.localName === localName;

const containers = (property: Xml.Element) => Xml.children(property, '*').filter(({ namespace }) => namespace === NAMESPACES.rdf);

const hasAttributes = (attributes: Record.ReadonlyRecord<string, string>) => (item: Xml.Element) => Record.every(attributes, (value, key) => item.attributes[key] === value);

const resolveName = (holder: Xml.Element, key: string) => Option.filter(Xml.resolveQName(holder, key), ({ localName }) => localName !== key);

const bindings = (scope: Xml.Namespaces | undefined): Record.ReadonlyRecord<string, string> =>
    pipe(
        Array.unfold(scope, (level) => Option.fromUndefinedOr(level).pipe(Option.map(({ declarations, parent }) => [declarations, parent] as const))),
        Array.reverse,
        Array.flatMap(Record.toEntries),
        Record.fromEntries,
    );

const binding = (scope: Record.ReadonlyRecord<string, string>, namespace: string, prefix: string): { readonly prefix: string; readonly declarations: Record.ReadonlyRecord<string, string> } =>
    Option.match(
        Record.findFirst(scope, (uri, bound) => uri === namespace && String.isNonEmpty(bound)),
        { onSome: ([bound]) => ({ prefix: bound, declarations: {} }), onNone: () => ({ prefix, declarations: { [prefix]: namespace } }) },
    );

const declareNamespaces = (holder: Xml.Element, declarations: Record.ReadonlyRecord<string, string>): Xml.Element => ({
    ...holder,
    attributes: { ...holder.attributes, ...Record.mapKeys(declarations, (prefix) => ['xmlns', prefix].filter(String.isNonEmpty).join(':')) },
    namespaces: { declarations, parent: holder.namespaces },
});

const rebindNamespaces = (namespaces: Xml.Namespaces | undefined) => {
    const bound = bindings(namespaces);
    return (item: Xml.Element) =>
        declareNamespaces(
            item,
            Record.filter(bindings(item.namespaces), (uri, key) => bound[key] !== uri),
        );
};

const resourceItem = (rdf: string, prefix: keyof typeof NAMESPACES, fields: Record.ReadonlyRecord<string, string | readonly Xml.Element[]>): Xml.Element => ({
    name: `${rdf}:li`,
    attributes: { [`${rdf}:parseType`]: 'Resource' },
    children: Record.collect(fields, (name, value) => ({ name: `${prefix}:${name}`, attributes: {}, children: Predicate.isString(value) ? [value] : [{ name: `${rdf}:Seq`, attributes: {}, children: value }] })),
});

const RDF: readonly Optic.Optional<Xml.Element, Xml.Element>[] = [
    Optic.id<Xml.Element>().refine(isRdf('RDF')),
    Optic.id<Xml.Element>()
        .key('children')
        .forEach((node) => node.refine(isRdf('RDF')))
        .at(0),
];

const DESCRIPTIONS = Optic.id<Xml.Element>()
    .key('children')
    .forEach((node) => node.refine(isRdf('Description')));

const findRdf = (root: Xml.Element) =>
    Array.findFirst(RDF, (optic) =>
        optic.getResult(root).pipe(
            Result.getSuccess,
            Option.map((rdf) => ({ optic, rdf })),
        ),
    );

const identifications = (described: readonly Xml.Element[]) =>
    pipe(
        described.flatMap((description) => [
            ...Record.toEntries(description.attributes).flatMap(([qualifiedName, text]) =>
                resolveName(description, qualifiedName).pipe(
                    Option.map((name) => ({ ...name, text })),
                    Option.toArray,
                ),
            ),
            ...Xml.children(description, '*')
                .filter(({ children }) => children.every(Predicate.isString))
                .flatMap((property) =>
                    Option.all({ namespace: Option.fromUndefinedOr(property.namespace), localName: Option.fromUndefinedOr(property.localName) }).pipe(
                        Option.map((name) => ({ ...name, text: Xml.text(property) })),
                        Option.toArray,
                    ),
                ),
        ]),
        Array.groupBy(({ namespace }) => namespace),
        Record.collect((namespace, group) => ({ namespace, properties: Record.fromIterableWith(group, ({ localName, text }) => [localName, text]) })),
        Array.flatMap((claim) =>
            Standard.of(claim).pipe(
                Option.map((standard) => ({ ...claim, standard })),
                Option.toArray,
            ),
        ),
    );

const withoutProperties =
    (isRemoved: (name: Pick<Xml.Element, 'namespace' | 'localName'>) => boolean) =>
    (description: Xml.Element): Xml.Element => ({ ...description, attributes: Record.filter(description.attributes, (_, key) => !Option.exists(resolveName(description, key), isRemoved)), children: description.children.filter((node) => Predicate.isString(node) || !isRemoved(node)) });

const decodePacket = Effect.fnUntraced(function* (bytes: Uint8Array) {
    const events = yield* Stream.make(bytes).pipe(Stream.pipeThroughChannel(Xml.decode({ namespaces: 'strict' })), Stream.runCollect);
    const root = yield* Stream.fromIterable(events).pipe(Stream.pipeThroughChannel(Xml.elements(['*'])), Stream.runHead, Effect.flatMap(Effect.fromOption));
    return { prolog: Array.takeWhile(events, Predicate.not(Predicate.isTagged('StartElement'))), root, epilog: pipe(events, Array.reverse, Array.takeWhile(Predicate.not(Predicate.isTagged('EndElement'))), Array.reverse) };
}, Effect.mapError(MALFORMED));

const readBoth = Effect.fnUntraced(function* (document: PdfDocument) {
    const { stored, entries } = yield* document.use('document information', (pdf, _, own) => {
        const trailer = pdf.getTrailer();
        const packet = Option.liftPredicate(trailer.get('Root', 'Metadata'), (stream) => stream.isStream());
        return { stored: Option.map(packet, (stream) => own(stream.readStream()).asUint8Array().slice()), entries: Record.getSomes(Record.map(FIELDS, ({ entry }, key) => ENTRIES[entry].read(trailer.get('Info', key)))) };
    });
    const packet = yield* Effect.transposeOption(Option.map(stored, decodePacket));
    const described = pipe(
        packet,
        Option.flatMap(({ root }) => findRdf(root)),
        Option.match({ onNone: () => [], onSome: ({ rdf }) => Optic.getAll(rdf, DESCRIPTIONS) }),
    );
    const statements = Record.map(FIELDS, ({ prefix, name }) =>
        Array.findFirst(described, (description) =>
            Xml.attribute(description, NAMESPACES[prefix], name).pipe(
                Option.orElse(() =>
                    Option.flatMap(Xml.child(description, qualified(NAMESPACES[prefix], name)), (property) =>
                        Option.match(Array.head(containers(property)), {
                            onNone: () => Option.some(Xml.text(property)),
                            onSome: (list) => {
                                const items = Xml.children(list, qualified(NAMESPACES.rdf, 'li'));
                                return Option.map(
                                    Option.orElse(Array.findFirst(items, hasAttributes(CONTAINERS.Alt)), () => Array.head(items)),
                                    Xml.text,
                                );
                            },
                        }),
                    ),
                ),
            ),
        ),
    );
    const [dictionary, xmp] = yield* Effect.all([decodeValid(Entries, entries), decodeValid(Statements, Record.getSomes(statements))]);
    return { packet, size: Option.match(stored, { onNone: () => 0, onSome: ({ length }) => length }), described, info: Info.make({ ...dictionary, ...xmp }) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Metadata };
