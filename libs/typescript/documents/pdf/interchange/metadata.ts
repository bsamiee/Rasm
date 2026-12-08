import { Array, DateTime, Effect, Optic, Option, pipe, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import type { DocumentPermission, PDFDocument, PDFObject } from 'mupdf';
import { Standard } from '#/conformance/standard';
import { PdfError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'mupdf' } as const satisfies PdfError['reason'];
const MALFORMED = PdfError.of({ _tag: 'Malformed' }, 'XMP metadata');
const NAMESPACES = {
    x: 'adobe:ns:meta/',
    rdf: 'http://www.w3.org/1999/02/22-rdf-syntax-ns#',
    dc: 'http://purl.org/dc/elements/1.1/',
    xmp: 'http://ns.adobe.com/xap/1.0/',
    pdf: 'http://ns.adobe.com/pdf/1.3/',
    pdfaExtension: 'http://www.aiim.org/pdfa/ns/extension/',
    pdfaSchema: 'http://www.aiim.org/pdfa/ns/schema#',
    pdfaProperty: 'http://www.aiim.org/pdfa/ns/property#',
} as const;
const PACKET = Record.map({ begin: 'begin="﻿" id="W5M0MpCehiHzreSzNTczkc9d"', end: 'end="w"' }, (data): Xml.ProcessingInstruction => ({ _tag: 'ProcessingInstruction', target: 'xpacket', data }));
const FRESH: readonly Xml.Event[] = [
    PACKET.begin,
    ...Xml.toEvents({ name: 'x:xmpmeta', namespace: NAMESPACES.x, localName: 'xmpmeta', attributes: { 'xmlns:x': NAMESPACES.x }, children: [{ name: 'rdf:RDF', namespace: NAMESPACES.rdf, localName: 'RDF', attributes: { 'xmlns:rdf': NAMESPACES.rdf }, children: [] }] }),
    PACKET.end,
];
const DATE = /^(?:D:)?(?<year>\d{4})(?<month>\d{2})?(?<day>\d{2})?(?<hour>\d{2})?(?<minute>\d{2})?(?<second>\d{2})?(?:(?<zone>[+\-Z])(?<zoneHour>\d{2})?'?(?<zoneMinute>\d{2})?'?)?$/u;
const ZONES: Record.ReadonlyRecord<string, number> = { '+': 1, '-': -1, Z: 0 };
const PERMISSIONS = { print: true, copy: true, edit: true, annotate: true, form: true, accessibility: true, assemble: true, 'print-hq': true } as const satisfies Record<DocumentPermission, true>;
const CONTAINERS = { Alt: { 'xml:lang': 'x-default' }, Seq: {}, Bag: {} } as const satisfies Record<string, Record.ReadonlyRecord<string, string>>;
const ENTRIES = {
    Text: { read: (value: PDFObject) => Option.liftPredicate(value, (entry) => entry.isString()).pipe(Option.map((entry) => entry.asString())), write: (document: PDFDocument, value: string) => document.newString(value) },
    Name: { read: (value: PDFObject) => Option.liftPredicate(value, (entry) => entry.isName()).pipe(Option.map((entry) => entry.asName())), write: (document: PDFDocument, value: string) => document.newName(value) },
} as const;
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
} as const satisfies Record<keyof Info, { readonly prefix: keyof typeof NAMESPACES; readonly name: string; readonly container: Option.Option<keyof typeof CONTAINERS>; readonly entry: keyof typeof ENTRIES }>;

// --- [MODELS] --------------------------------------------------------------------------

const seconds = (instant: DateTime.Utc) => instant.pipe(DateTime.startOf('second'), DateTime.formatIso).replace(/\.\d+(?=Z$)/u, '');

const PdfDate = Schema.String.pipe(
    Schema.decodeTo(Schema.DateTimeUtc, {
        decode: SchemaGetter.transformEffect((text, options) =>
            pipe(
                Option.fromNullishOr(DATE.exec(text)?.groups),
                Option.flatMap(({ zone = 'Z', zoneHour = '0', zoneMinute = '0', ...parts }) =>
                    Option.all({ local: DateTime.make(Record.map(Record.filter(parts, Predicate.isNotUndefined), Number)), sign: Record.get(ZONES, zone) }).pipe(Option.map(({ local, sign }) => DateTime.subtract(local, { minutes: sign * (Number(zoneHour) * 60 + Number(zoneMinute)) }))),
                ),
                Effect.fromOption,
                Effect.mapError(() => new SchemaIssue.InvalidValue({ expected: 'an ISO 32000-2 date' }, text, options)),
            ),
        ),
        encode: SchemaGetter.transform((instant) => `D:${seconds(instant).replaceAll(/[-:T]/gu, '')}`),
    }),
);

const XmpDate = Schema.String.pipe(Schema.decodeTo(Schema.DateTimeUtc, { decode: SchemaGetter.dateTimeUtcFromInput(), encode: SchemaGetter.transform(seconds) }));

const Trapped = Schema.Literals(['True', 'False', 'Unknown']).pipe(Schema.optionalKey);

const spelled = <D extends Schema.Codec<DateTime.Utc, unknown>>(date: D) => ({
    Title: Schema.optionalKey(Schema.String),
    Author: Schema.optionalKey(Schema.String),
    Subject: Schema.optionalKey(Schema.String),
    Keywords: Schema.optionalKey(Schema.String),
    Creator: Schema.optionalKey(Schema.String),
    Producer: Schema.optionalKey(Schema.String),
    CreationDate: Schema.optionalKey(date),
    ModDate: Schema.optionalKey(date),
    Trapped,
});

class Info extends Schema.Opaque<Info>()(Schema.DateTimeUtc.pipe(spelled, Schema.Struct)) {}

const Entries = PdfDate.pipe(spelled, Schema.Struct);
const Statements = XmpDate.pipe(spelled, Schema.Struct);

class OutputIntent extends Schema.Opaque<OutputIntent>()(
    Schema.Struct({
        subtype: Schema.String,
        condition: Schema.Option(Schema.String),
        identifier: Schema.Option(Schema.String),
        registry: Schema.Option(Schema.String),
        info: Schema.Option(Schema.String),
        profile: Schema.Option(Schema.Struct({ components: Schema.Int })),
    }),
) {}

class Properties extends Schema.Opaque<Properties>()(
    Schema.Struct({
        info: Info,
        language: Schema.Option(Schema.instanceOf(Intl.Locale)),
        version: Schema.Finite,
        claims: Schema.Array(Standard),
        displayTitle: Schema.Boolean,
        outputIntents: Schema.Array(OutputIntent),
        encryption: Schema.Option(Schema.String),
        permissions: Schema.ReadonlySet(Schema.Literals(Struct.keys(PERMISSIONS))),
        repaired: Schema.Boolean,
        versions: Schema.Int,
        pages: Schema.Int,
    }),
) {}

class Changes extends Schema.Opaque<Changes>()(
    Schema.Struct({
        info: Schema.optionalKey(Info),
        language: Schema.optionalKey(Schema.instanceOf(Intl.Locale)),
        claims: Standard.pipe(Schema.Array, Schema.optionalKey),
        displayTitle: Schema.optionalKey(Schema.Boolean),
    }),
) {}

const Format = Schema.TemplateLiteralParser([Schema.Literal('PDF '), Schema.Finite]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const edit = (subject: string, apply: () => void) => Effect.try({ try: apply, catch: PdfError.of(ENGINE, subject) });

const held = (owner: PDFObject, key: string, make: () => PDFObject): PDFObject =>
    Option.liftPredicate(owner.get(key), (value) => !value.isNull()).pipe(
        Option.getOrElse(() => {
            const made = make();
            owner.put(key, made);
            return made;
        }),
    );

const mirrored = (standard: typeof Standard.Type) => ({ A: false, X: true, UA: false, E: false, VT: false } as const satisfies Record<(typeof Standard.facts)[typeof standard]['family'], boolean>)[Standard.facts[standard].family];

const lenient = (codec: typeof Entries, raw: Record.ReadonlyRecord<string, string>) => Schema.decodeEffect(codec)(Record.filter(raw, (value, key) => Option.isSome(Schema.decodeOption(codec)({ [key]: value })))).pipe(Effect.orDie);

const rows = (encoded: Partial<Record<keyof typeof FIELDS, string>>) =>
    Struct.keys(FIELDS).flatMap((key) =>
        Option.fromUndefinedOr(encoded[key]).pipe(
            Option.map((value) => ({ value, field: FIELDS[key], key })),
            Option.toArray,
        ),
    );

const named = (namespace: string, name: Option.Option<string>) => (node: { readonly namespace?: string | undefined; readonly localName?: string | undefined }) => node.namespace === namespace && Option.match(name, { onNone: () => true, onSome: (local) => node.localName === local });

const child =
    (namespace: string, name: Option.Option<string>) =>
    (node: Xml.Element | string): node is Xml.Element =>
        !Predicate.isString(node) && named(namespace, name)(node);

const content = (node: Xml.Element | string): string => (Predicate.isString(node) ? node : node.children.map(content).join(''));

const carries = (attributes: Record.ReadonlyRecord<string, string>) => (item: Xml.Element) => Record.every(attributes, (value, key) => item.attributes[key] === value);

const resolved = (holder: Xml.Element, key: string) => Option.filter(Xml.resolveQName(holder, key), ({ localName }) => localName !== key);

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
        {
            onSome: ([bound]) => ({ prefix: bound, declarations: {} }),
            onNone: () => ({ prefix, declarations: { [prefix]: namespace } }),
        },
    );

const declared = (holder: Xml.Element, declarations: Record.ReadonlyRecord<string, string>): Xml.Element => ({
    ...holder,
    attributes: { ...holder.attributes, ...Record.mapKeys(declarations, (prefix) => ['xmlns', prefix].filter(String.isNonEmpty).join(':')) },
    namespaces: { declarations, parent: holder.namespaces },
});

const moved = (namespaces: Xml.Namespaces | undefined) => {
    const bound = bindings(namespaces);
    return (item: Xml.Element) =>
        declared(
            item,
            Record.filter(bindings(item.namespaces), (uri, key) => bound[key] !== uri),
        );
};

const structure = (rdf: string, prefix: keyof typeof NAMESPACES, fields: Record.ReadonlyRecord<string, string | readonly Xml.Element[]>): Xml.Element => ({
    name: `${rdf}:li`,
    attributes: { [`${rdf}:parseType`]: 'Resource' },
    children: Record.collect(fields, (name, value) => ({ name: `${prefix}:${name}`, attributes: {}, children: Predicate.isString(value) ? [value] : [{ name: `${rdf}:Seq`, attributes: {}, children: value }] })),
});

const RDF: readonly Optic.Optional<Xml.Element, Xml.Element>[] = [
    Optic.id<Xml.Element>().refine(child(NAMESPACES.rdf, Option.some('RDF'))),
    Optic.id<Xml.Element>()
        .key('children')
        .forEach((node) => node.refine(child(NAMESPACES.rdf, Option.some('RDF'))))
        .at(0),
];

const DESCRIPTIONS = Optic.id<Xml.Element>()
    .key('children')
    .forEach((node) => node.refine(child(NAMESPACES.rdf, Option.some('Description'))));

const located = (root: Xml.Element) =>
    Array.findFirst(RDF, (optic) =>
        optic.getResult(root).pipe(
            Result.getSuccess,
            Option.map((rdf) => ({ optic, rdf })),
        ),
    );

const identifications = (described: readonly Xml.Element[]) =>
    pipe(
        described.flatMap((description) => [
            ...Record.toEntries(description.attributes).flatMap(([written, text]) =>
                resolved(description, written).pipe(
                    Option.map((name) => ({ ...name, written, text })),
                    Option.toArray,
                ),
            ),
            ...description.children
                .filter((node): node is Xml.Element => !Predicate.isString(node) && node.children.every(Predicate.isString))
                .flatMap((property) =>
                    Option.all({ namespace: Option.fromUndefinedOr(property.namespace), localName: Option.fromUndefinedOr(property.localName) }).pipe(
                        Option.map((name) => ({ ...name, written: property.name, text: content(property) })),
                        Option.toArray,
                    ),
                ),
        ]),
        Array.groupBy(({ namespace }) => namespace),
        Record.values,
        Array.flatMap((group) => {
            const { namespace, written } = Array.headNonEmpty(group);
            const properties = Record.fromIterableWith(group, ({ localName, text }) => [localName, text]);
            return Standard.of({ namespace, prefix: Array.dropRight(written.split(':'), 1).join(''), properties }).pipe(
                Option.map((standard) => ({ standard, namespace, properties })),
                Option.toArray,
            );
        }),
    );

const strike =
    (namespace: string, name: Option.Option<string>) =>
    (description: Xml.Element): Xml.Element => ({
        ...description,
        attributes: Record.filter(description.attributes, (_, key) => !Option.exists(resolved(description, key), named(namespace, name))),
        children: description.children.filter(Predicate.not(child(namespace, name))),
    });

const unpacked = (events: readonly Xml.Event[]) =>
    Stream.fromIterable(events).pipe(
        Stream.pipeThroughChannel(Xml.elements(['*'])),
        Stream.runHead,
        Effect.flatMap(Effect.fromOption),
        Effect.map((root) => ({
            prolog: Array.takeWhile(events, Predicate.not(Predicate.isTagged('StartElement'))),
            root,
            epilog: pipe(events, Array.reverse, Array.takeWhile(Predicate.not(Predicate.isTagged('EndElement'))), Array.reverse),
        })),
    );

const current = Effect.fnUntraced(function* (document: PDFDocument) {
    const { stored, entries } = yield* Effect.try({
        try: () => {
            const trailer = document.getTrailer();
            return {
                stored: Option.liftPredicate(trailer.get('Root', 'Metadata'), (stream) => stream.isStream()).pipe(Option.map((stream) => stream.readStream().asUint8Array())),
                entries: Record.getSomes(Record.map(FIELDS, ({ entry }, key) => ENTRIES[entry].read(trailer.get('Info', key)))),
            };
        },
        catch: PdfError.of(ENGINE, 'document information'),
    });
    const packet = yield* stored.pipe(
        Option.map((bytes) => Stream.make(bytes).pipe(Stream.pipeThroughChannel(Xml.decode({ namespaces: 'strict' })), Stream.runCollect, Effect.flatMap(unpacked))),
        Effect.transposeOption,
        Effect.mapError(MALFORMED),
    );
    const described = pipe(
        packet,
        Option.flatMap(({ root }) => located(root)),
        Option.match({ onNone: () => [], onSome: ({ rdf }) => Optic.getAll(rdf, DESCRIPTIONS) }),
    );
    const statements = Record.map(FIELDS, ({ prefix, name }) =>
        Array.findFirst(described, (description) =>
            Xml.attribute(description, NAMESPACES[prefix], name).pipe(
                Option.orElse(() =>
                    Array.findFirst(description.children, child(NAMESPACES[prefix], Option.some(name))).pipe(
                        Option.flatMap((property) =>
                            Option.match(Array.findFirst(property.children, child(NAMESPACES.rdf, Option.none())), {
                                onNone: () => Option.some(content(property)),
                                onSome: (list) => {
                                    const items = list.children.filter(child(NAMESPACES.rdf, Option.some('li')));
                                    return Array.findFirst(items, carries(CONTAINERS.Alt)).pipe(
                                        Option.orElse(() => Array.head(items)),
                                        Option.map(content),
                                    );
                                },
                            }),
                        ),
                    ),
                ),
            ),
        ),
    );
    const [dictionary, xmp] = yield* Effect.all([lenient(Entries, entries), lenient(Statements, Record.getSomes(statements))]);
    return { packet, size: Option.match(stored, { onNone: () => 0, onSome: ({ length }) => length }), described, info: Info.make({ ...dictionary, ...xmp }) };
});

const read = Effect.fn('Metadata.read')(function* (document: PDFDocument) {
    const { described, info } = yield* current(document);
    const facts = yield* Effect.try({
        try: () => {
            const catalog = document.getTrailer().get('Root');
            const intents = catalog.get('OutputIntents');
            return {
                format: document.getMetaData('format'),
                language: ENTRIES.Text.read(catalog.get('Lang')).pipe(Option.flatMap(Option.liftThrowable((tag: string) => new Intl.Locale(tag)))),
                displayTitle: catalog.get('ViewerPreferences', 'DisplayDocTitle').asBoolean(),
                outputIntents: Array.allocate(intents.length)
                    .keys()
                    .map((index) => intents.get(index).resolve())
                    .flatMap((intent) =>
                        ENTRIES.Name.read(intent.get('S')).pipe(
                            Option.map((subtype) =>
                                OutputIntent.make({
                                    subtype,
                                    condition: ENTRIES.Text.read(intent.get('OutputCondition')),
                                    identifier: ENTRIES.Text.read(intent.get('OutputConditionIdentifier')),
                                    registry: ENTRIES.Text.read(intent.get('RegistryName')),
                                    info: ENTRIES.Text.read(intent.get('Info')),
                                    profile: Option.liftPredicate(intent.get('DestOutputProfile'), (profile) => profile.isStream()).pipe(Option.map((profile) => ({ components: profile.get('N').asNumber() }))),
                                }),
                            ),
                            Option.toArray,
                        ),
                    )
                    .toArray(),
                encryption: Option.liftPredicate(document.getTrailer().get('Encrypt'), (encrypt) => !encrypt.isNull()).pipe(Option.flatMap(() => Option.fromUndefinedOr(document.getMetaData('encryption')))),
                permissions: new Set(Struct.keys(PERMISSIONS).filter((permission) => document.hasPermission(permission))),
                repaired: document.wasRepaired(),
                versions: document.countVersions(),
                pages: document.countPages(),
            };
        },
        catch: PdfError.of(ENGINE, 'metadata'),
    });
    const [, version] = yield* Schema.decodeUnknownEffect(Format)(facts.format).pipe(Effect.mapError(PdfError.of(ENGINE, 'document format')));
    return Properties.make({ ...Struct.omit(facts, ['format']), info, version, claims: identifications(described).map(({ standard }) => standard) });
});

const write = Effect.fn('Metadata.write')(function* (document: PDFDocument, { info, language, claims, displayTitle }: Changes) {
    yield* Effect.all(
        Array.getSomes([
            Option.fromUndefinedOr(language).pipe(
                Option.map((locale) =>
                    edit('document language', () => {
                        document.getTrailer().get('Root').put('Lang', document.newString(locale.toString()));
                    }),
                ),
            ),
            Option.fromUndefinedOr(displayTitle).pipe(
                Option.map((shown) =>
                    edit('viewer preferences', () => {
                        held(document.getTrailer().get('Root'), 'ViewerPreferences', () => document.newDictionary()).put('DisplayDocTitle', shown);
                    }),
                ),
            ),
        ]),
        { discard: true },
    );
    const identify = Effect.gen(function* () {
        const given = info ?? Info.make({});
        const { packet, size, described, info: stored } = yield* current(document);
        const at = yield* Option.match(Option.firstSomeOf([Option.fromUndefinedOr(given.ModDate), Option.fromUndefinedOr(stored.ModDate)]), { onNone: () => DateTime.now, onSome: Effect.succeed });
        const entries = yield* Schema.encodeEffect(Entries)(given).pipe(Effect.orDie);
        const statements = yield* Schema.encodeEffect(Statements)(given).pipe(Effect.orDie);
        const withdrawn = (claims === undefined ? [] : identifications(described)).map((identification) => ({ ...identification, mirror: mirrored(identification.standard) }));
        const claimed = (claims ?? []).map((standard) => ({ claim: Standard.claim(standard, at), mirror: mirrored(standard) }));
        const replaced = new Set([...withdrawn.map(({ namespace }) => namespace), ...claimed.map(({ claim }) => claim.namespace)]);
        yield* edit('document information', () => {
            const trailer = document.getTrailer();
            withdrawn
                .filter(({ mirror }) => mirror)
                .forEach(({ properties }) => {
                    Record.keys(properties).forEach((key) => {
                        trailer.get('Info').delete(key);
                    });
                });
            Array.match([...rows(entries).map(({ key, value, field }) => [key, ENTRIES[field.entry].write(document, value)] as const), ...claimed.filter(({ mirror }) => mirror).flatMap(({ claim }) => Record.toEntries(claim.properties).map(([key, value]) => [key, document.newString(value)] as const))], {
                onEmpty: () => undefined,
                onNonEmpty: (placed) => {
                    const dictionary = held(trailer, 'Info', () => document.addObject(document.newDictionary()));
                    placed.forEach(([key, value]) => {
                        dictionary.put(key, value);
                    });
                },
            });
        });
        const { prolog, root, epilog } = yield* Option.match(packet, { onNone: () => unpacked(FRESH).pipe(Effect.mapError(MALFORMED)), onSome: Effect.succeed });
        const { optic, rdf } = yield* Effect.fromOption(located(root)).pipe(Effect.mapError(MALFORMED));
        const prepared = Array.match(Optic.getAll(rdf, DESCRIPTIONS), {
            onEmpty: () => {
                const { prefix, declarations } = binding(bindings(rdf.namespaces), NAMESPACES.rdf, 'rdf');
                const made = declared({ name: `${prefix}:Description`, namespace: NAMESPACES.rdf, localName: 'Description', attributes: { [`${prefix}:about`]: '' }, children: [], namespaces: rdf.namespaces }, declarations);
                return { rdf: { ...rdf, children: [...rdf.children, made] }, described: Array.of(made) };
            },
            onNonEmpty: (found) => ({ rdf, described: found }),
        });
        const schemas = Option.fromUndefinedOr(claims).pipe(
            Option.map((standards) => ({
                added: Standard.extensions(standards),
                kept: prepared.described
                    .flatMap((description) => description.children.filter(child(NAMESPACES.pdfaExtension, Option.some('schemas'))))
                    .flatMap((property) => property.children.filter(child(NAMESPACES.rdf, Option.some('Bag'))))
                    .flatMap((bag) => bag.children.filter(child(NAMESPACES.rdf, Option.some('li'))))
                    .filter(
                        (item) =>
                            !Option.exists(
                                Array.findFirst([item, ...item.children.filter(child(NAMESPACES.rdf, Option.some('Description')))], (resource) =>
                                    Xml.attribute(resource, NAMESPACES.pdfaSchema, 'namespaceURI').pipe(Option.orElse(() => Array.findFirst(resource.children, child(NAMESPACES.pdfaSchema, Option.some('namespaceURI'))).pipe(Option.map(content)))),
                                ),
                                (uri) => replaced.has(uri),
                            ),
                    ),
            })),
        );
        const edited = [
            ...rows(statements).map(({ value, field }) => ({
                namespace: NAMESPACES[field.prefix],
                prefix: field.prefix,
                name: field.name,
                value: Option.match(field.container, {
                    onNone: () => value,
                    onSome: (kind) => ({ kind, items: (bound: string, namespaces: Xml.Namespaces | undefined) => [{ name: `${bound}:li`, namespace: NAMESPACES.rdf, localName: 'li', attributes: CONTAINERS[kind], namespaces, children: [value] }] }),
                }),
            })),
            ...claimed.flatMap(({ claim }) => Record.toEntries(claim.properties).map(([name, value]) => ({ namespace: claim.namespace, prefix: claim.prefix, name, value }))),
            ...Option.toArray(schemas)
                .filter(({ added, kept }) => added.length + kept.length > 0)
                .map(({ added, kept }) => ({
                    namespace: NAMESPACES.pdfaExtension,
                    prefix: 'pdfaExtension',
                    name: 'schemas',
                    value: {
                        kind: 'Bag' as const,
                        items: (bound: string, namespaces: Xml.Namespaces | undefined) => [
                            ...added.map(({ property, ...fields }) => declared(structure(bound, 'pdfaSchema', { ...fields, property: property.map((field) => structure(bound, 'pdfaProperty', field)) }), Struct.pick(NAMESPACES, ['pdfaSchema', 'pdfaProperty']))),
                            ...kept.map(moved(namespaces)),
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
                const [free, taken] = Record.partition({ ...property.declarations, ...list.declarations }, (uri, key) => (Record.has(scope, key) ? Result.fail(uri) : Result.succeed(uri)));
                const anchored = declared(head, free);
                const shell = declared({ name: `${property.prefix}:${name}`, namespace, localName: name, attributes: {}, children: [], namespaces: anchored.namespaces }, taken);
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
                                      .flatMap((description) => description.children.filter(child(namespace, Option.some(name))))
                                      .flatMap((previous) => previous.children.filter(child(NAMESPACES.rdf, Option.none())))
                                      .flatMap((items) => items.children.filter(child(NAMESPACES.rdf, Option.some('li'))))
                                      .filter(Predicate.not(carries(CONTAINERS[value.kind])))
                                      .map(moved(shell.namespaces)),
                              ],
                          },
                      ];
                return pipe(
                    descriptions,
                    Array.setHeadNonEmpty(anchored),
                    Array.map(strike(namespace, Option.some(name))),
                    Array.modifyHeadNonEmpty((first) => ({ ...first, children: [...first.children, { ...shell, children: values }] })),
                );
            },
            [...withdrawn.map(({ namespace }) => strike(namespace, Option.none())), ...Option.toArray(schemas).map(() => strike(NAMESPACES.pdfaExtension, Option.some('schemas')))].reduce<Array.NonEmptyReadonlyArray<Xml.Element>>((descriptions, cut) => Array.map(descriptions, cut), prepared.described),
        );
        const encoded = (padding: string) => Stream.fromIterable<Xml.Event>([...prolog, ...Xml.toEvents(optic.replace(DESCRIPTIONS.replace(edited, prepared.rdf), root)), { _tag: 'Text', text: padding }, ...epilog]).pipe(Stream.pipeThroughChannel(Xml.encode()), Stream.mkArrayBuffer, Effect.mapError(MALFORMED));
        const measured = yield* encoded('');
        const bytes = yield* encoded(' '.repeat(Math.max(0, size - measured.byteLength)));
        yield* edit('XMP metadata', () => {
            const catalog = document.getTrailer().get('Root');
            Option.match(
                Option.liftPredicate(catalog.get('Metadata'), (stream) => stream.isStream()),
                {
                    onSome: (stream) => {
                        stream.writeStream(bytes);
                    },
                    onNone: () => {
                        catalog.put('Metadata', document.addStream(bytes, { Type: 'Metadata', Subtype: 'XML' }));
                    },
                },
            );
        });
    });
    yield* Effect.when(identify, Effect.succeed(info !== undefined || claims !== undefined));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Metadata = { Info, OutputIntent, Properties, Changes, read, write } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Metadata };
