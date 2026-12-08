import { DOMImplementation, DOMParser, type Document, type Element, MIME_TYPE, NAMESPACE, onWarningStopParsing, XMLSerializer } from '@xmldom/xmldom';
import { Array, DateTime, Effect, Option, pipe, Predicate, Record, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import type { DocumentPermission, PDFDocument, PDFObject } from 'mupdf';
import { PdfError } from '#/errors';
import { Standard } from '#/standard';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'mupdf' } as const satisfies PdfError['reason'];
const NAMESPACES = { x: 'adobe:ns:meta/', rdf: 'http://www.w3.org/1999/02/22-rdf-syntax-ns#', dc: 'http://purl.org/dc/elements/1.1/', xmp: 'http://ns.adobe.com/xap/1.0/', pdf: 'http://ns.adobe.com/pdf/1.3/' } as const;
const RESERVED: ReadonlySet<string> = new Set([NAMESPACES.rdf, NAMESPACE.XML, NAMESPACE.XMLNS]);
const PACKET = { begin: 'begin="﻿" id="W5M0MpCehiHzreSzNTczkc9d"', end: 'end="w"' } as const;
const DATE = /^(?:D:)?(?<year>\d{4})(?<month>\d{2})?(?<day>\d{2})?(?<hour>\d{2})?(?<minute>\d{2})?(?<second>\d{2})?(?:(?<zone>[+\-Z])(?<zoneHour>\d{2})?'?(?<zoneMinute>\d{2})?'?)?$/u;
const ZONES: Record.ReadonlyRecord<string, number> = { '+': 1, '-': -1, Z: 0 };
const PERMISSIONS = { print: true, copy: true, edit: true, annotate: true, form: true, accessibility: true, assemble: true, 'print-hq': true } as const satisfies Record<DocumentPermission, true>;
const CONTAINERS = {
    Alt: {
        mark: (item: Element): void => {
            item.setAttributeNS(NAMESPACE.XML, 'xml:lang', 'x-default');
        },
        kept: (items: readonly Element[]) => items.filter((item) => item.getAttributeNS(NAMESPACE.XML, 'lang') !== 'x-default'),
    },
    Seq: { mark: (_: Element): void => undefined, kept: (_: readonly Element[]): readonly Element[] => [] },
} as const;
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

const mirrored = (standard: typeof Standard.Type) => Effect.map(Standard.facts(standard), ({ family }) => ({ A: false, X: true, UA: false, E: false, VT: false } as const satisfies Record<typeof family, boolean>)[family]);

const lenient = (codec: typeof Entries, raw: Record.ReadonlyRecord<string, string>) => Schema.decodeEffect(codec)(Record.filter(raw, (value, key) => Option.isSome(Schema.decodeOption(codec)({ [key]: value })))).pipe(Effect.orDie);

const rows = (encoded: Partial<Record<keyof typeof FIELDS, string>>) =>
    Struct.keys(FIELDS).flatMap((key) =>
        Option.fromUndefinedOr(encoded[key]).pipe(
            Option.map((value) => ({ value, field: FIELDS[key], key })),
            Option.toArray,
        ),
    );

const children = (element: Element): readonly Element[] => Array.fromIterable(element.children);

const named = (namespace: string, name: Option.Option<string>) => (node: { readonly namespaceURI: string | null; readonly localName: string | null }) => node.namespaceURI === namespace && Option.match(name, { onNone: () => true, onSome: (local) => node.localName === local });

const descriptions = (packet: Document): readonly Element[] => Array.fromIterable(packet.getElementsByTagNameNS(NAMESPACES.rdf, 'RDF')).flatMap((rdf) => children(rdf).filter(named(NAMESPACES.rdf, Option.some('Description'))));

const describe = (packet: Document): Element => {
    const description = packet.createElementNS(NAMESPACES.rdf, 'rdf:Description');
    description.setAttributeNS(NAMESPACES.rdf, 'rdf:about', '');
    return description;
};

const identifications = (described: readonly Element[]) =>
    pipe(
        described.flatMap((description) => [
            ...Array.fromIterable(description.attributes).map((attribute) => ({ namespace: attribute.namespaceURI, prefix: attribute.prefix, name: attribute.localName, text: Option.some(attribute.value) })),
            ...children(description)
                .filter((property) => children(property).length === 0)
                .map((property) => ({ namespace: property.namespaceURI, prefix: property.prefix, name: property.localName, text: Option.fromNullOr(property.textContent) })),
        ]),
        Array.flatMap(({ namespace, prefix, name, text }) => Option.all({ namespace: Option.fromNullOr(namespace).pipe(Option.filter((uri) => !RESERVED.has(uri))), prefix: Option.fromNullOr(prefix), name: Option.fromNullOr(name), text }).pipe(Option.toArray)),
        Array.groupBy(({ namespace }) => namespace),
        Record.values,
        Array.flatMap((group) => {
            const { namespace, prefix } = Array.headNonEmpty(group);
            const properties = Record.fromIterableWith(group, ({ name, text }) => [name, text]);
            return Standard.of({ namespace, prefix, properties }).pipe(
                Option.map((standard) => ({ standard, namespace, properties })),
                Option.toArray,
            );
        }),
    );

const strike = (described: readonly Element[], namespace: string, name: Option.Option<string>): void => {
    described.forEach((description) => {
        Array.fromIterable(description.attributes)
            .filter(named(namespace, name))
            .forEach((attribute) => {
                description.removeAttributeNode(attribute);
            });
        children(description)
            .filter(named(namespace, name))
            .forEach((property) => {
                description.removeChild(property);
            });
    });
};

const assert = (packet: Document, described: Array.NonEmptyReadonlyArray<Element>, { namespace, prefix, name, container, text }: { readonly namespace: string; readonly prefix: string; readonly name: string; readonly container: Option.Option<keyof typeof CONTAINERS>; readonly text: string }): void => {
    const head = Array.headNonEmpty(described);
    const qualified = (uri: string, fallback: string, local: string) =>
        `${Option.fromNullOr(head.lookupPrefix(uri)).pipe(
            Option.getOrElse(() => {
                Option.liftPredicate(fallback, (free) => head.lookupNamespaceURI(free) === null)
                    .pipe(Option.toArray)
                    .forEach((free) => {
                        head.setAttributeNS(NAMESPACE.XMLNS, `xmlns:${free}`, uri);
                    });
                return fallback;
            }),
        )}:${local}`;
    const existing = described
        .flatMap((description) => children(description).filter(named(namespace, Option.some(name))))
        .flatMap(children)
        .flatMap(children);
    const property = packet.createElementNS(namespace, qualified(namespace, prefix, name));
    Option.match(container, {
        onNone: () => {
            property.textContent = text;
        },
        onSome: (kind) => {
            const list = packet.createElementNS(NAMESPACES.rdf, qualified(NAMESPACES.rdf, 'rdf', kind));
            const item = packet.createElementNS(NAMESPACES.rdf, qualified(NAMESPACES.rdf, 'rdf', 'li'));
            item.textContent = text;
            CONTAINERS[kind].mark(item);
            [item, ...CONTAINERS[kind].kept(existing)].forEach((entry) => {
                list.appendChild(entry);
            });
            property.appendChild(list);
        },
    });
    strike(described, namespace, Option.some(name));
    head.appendChild(property);
};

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
    const packet = yield* Effect.try({
        try: () => Option.map(stored, (bytes) => new DOMParser({ onError: onWarningStopParsing }).parseFromString(new TextDecoder().decode(bytes), MIME_TYPE.XML_TEXT)),
        catch: PdfError.of({ _tag: 'Malformed' }, 'XMP metadata'),
    });
    const described = Option.match(packet, { onNone: () => [], onSome: descriptions });
    const statements = Record.map(FIELDS, ({ prefix, name }) =>
        Array.findFirst(described, (description) =>
            Option.fromNullOr(description.getAttributeNS(NAMESPACES[prefix], name)).pipe(
                Option.orElse(() =>
                    Array.findFirst(children(description), named(NAMESPACES[prefix], Option.some(name))).pipe(
                        Option.flatMap((property) =>
                            Option.match(Array.head(children(property).filter(named(NAMESPACES.rdf, Option.none()))), {
                                onNone: () => Option.some(property),
                                onSome: (list) => {
                                    const items = children(list).filter(named(NAMESPACES.rdf, Option.some('li')));
                                    return Array.findFirst(items, (item) => item.getAttributeNS(NAMESPACE.XML, 'lang') === 'x-default').pipe(Option.orElse(() => Array.head(items)));
                                },
                            }),
                        ),
                        Option.flatMap((node) => Option.fromNullOr(node.textContent)),
                    ),
                ),
            ),
        ),
    );
    const [dictionary, xmp] = yield* Effect.all([lenient(Entries, entries), lenient(Statements, Record.getSomes(statements))]);
    return { packet, described, info: Info.make({ ...dictionary, ...xmp }) };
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
        const { packet, described, info: stored } = yield* current(document);
        const at = yield* Option.match(Option.firstSomeOf([Option.fromUndefinedOr(given.ModDate), Option.fromUndefinedOr(stored.ModDate)]), { onNone: () => DateTime.now, onSome: Effect.succeed });
        const entries = yield* Schema.encodeEffect(Entries)(given).pipe(Effect.orDie);
        const statements = yield* Schema.encodeEffect(Statements)(given).pipe(Effect.orDie);
        const withdrawn = yield* Effect.forEach(claims === undefined ? [] : identifications(described), (identification) => Effect.map(mirrored(identification.standard), (mirror) => ({ ...identification, mirror })));
        const claimed = yield* Effect.forEach(claims ?? [], (standard) => Effect.all({ claim: Standard.claim(standard, at), mirror: mirrored(standard) }));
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
        const edited = Option.getOrElse(packet, () => {
            const created = new DOMImplementation().createDocument(null, '', null);
            const meta = created.createElementNS(NAMESPACES.x, 'x:xmpmeta');
            const rdf = created.createElementNS(NAMESPACES.rdf, 'rdf:RDF');
            rdf.setAttributeNS(NAMESPACE.XMLNS, 'xmlns:rdf', NAMESPACES.rdf);
            rdf.appendChild(describe(created));
            meta.appendChild(rdf);
            [created.createProcessingInstruction('xpacket', PACKET.begin), meta, created.createProcessingInstruction('xpacket', PACKET.end)].forEach((node) => {
                created.appendChild(node);
            });
            return created;
        });
        const target = yield* Effect.try({
            try: () =>
                Option.liftPredicate(descriptions(edited), Array.isReadonlyArrayNonEmpty).pipe(
                    Option.orElse(() =>
                        Array.head(Array.fromIterable(edited.getElementsByTagNameNS(NAMESPACES.rdf, 'RDF'))).pipe(
                            Option.map((rdf) => {
                                const description = describe(edited);
                                rdf.appendChild(description);
                                return Array.of(description);
                            }),
                        ),
                    ),
                ),
            catch: PdfError.of({ _tag: 'Malformed' }, 'XMP metadata'),
        }).pipe(Effect.flatMap((found) => found.pipe(Effect.fromOption, Effect.mapError(PdfError.of({ _tag: 'Malformed' }, 'XMP metadata')))));
        yield* edit('XMP metadata', () => {
            withdrawn.forEach(({ namespace }) => {
                strike(target, namespace, Option.none());
            });
            rows(statements).forEach(({ value, field }) => {
                assert(edited, target, { namespace: NAMESPACES[field.prefix], prefix: field.prefix, name: field.name, container: field.container, text: value });
            });
            claimed.forEach(({ claim }) => {
                Record.toEntries(claim.properties).forEach(([name, text]) => {
                    assert(edited, target, { namespace: claim.namespace, prefix: claim.prefix, name, container: Option.none(), text });
                });
            });
            const bytes = new TextEncoder().encode(new XMLSerializer().serializeToString(edited));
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
