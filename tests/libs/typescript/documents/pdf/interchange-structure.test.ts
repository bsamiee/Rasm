import { assert, describe, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { ContentStreamParser, ops, PdfDict, PdfNumber } from '@libpdf/core';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { PdfError } from '@rasm/pdf/errors';
import { Annotations } from '@rasm/pdf/interactive/annotations';
import { Forms } from '@rasm/pdf/interactive/forms';
import { Navigation } from '@rasm/pdf/interactive/navigation';
import { Attachments } from '@rasm/pdf/interchange/attachments';
import { Metadata } from '@rasm/pdf/interchange/metadata';
import { Role } from '@rasm/pdf/interchange/role';
import { Structure } from '@rasm/pdf/interchange/structure';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Cause, DateTime, Effect, Equal, Layer, Optic, Option, Schema } from 'effect';
import { MIMEType } from 'whatwg-mimetype';
import { Fixtures } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DECODER = new TextDecoder('latin1');
const ENCODER = new TextEncoder();
const EPOCH_SECOND = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 4_102_444_800 }));
const HEADING_LEVEL = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 99 }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const blankElement = ({
    name,
    role,
    kids,
    id = Option.none(),
    alt = Option.none(),
    namespace = Option.none(),
    attributes = [],
}: {
    readonly name: string;
    readonly role: Option.Option<Role>;
    readonly kids: readonly (typeof Structure.Node.Type)[];
    readonly id?: Option.Option<string>;
    readonly alt?: Option.Option<string>;
    readonly namespace?: Option.Option<string>;
    readonly attributes?: readonly (typeof Structure.Attribute.Type)[];
}): typeof Structure.Element.Type =>
    Structure.Element.make({
        name,
        role,
        namespace,
        title: Option.none(),
        alt,
        actualText: Option.none(),
        expansion: Option.none(),
        language: Option.none(),
        id,
        attributes,
        kids,
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@libpdf/core ContentStreamParser and normalized marked-content operators patch guard', () => {
    it('normalizes tag and string property list names in MP, DP, BMC, and BDC operators', () => {
        assert.strictEqual(DECODER.decode(ops.designateMarkedContentPoint('Artifact').toBytes()), '/Artifact MP');
        assert.strictEqual(DECODER.decode(ops.designateMarkedContentPointProps('Artifact', 'Prop0').toBytes()), '/Artifact /Prop0 DP');
        assert.strictEqual(DECODER.decode(ops.beginMarkedContent('P').toBytes()), '/P BMC');
        assert.strictEqual(DECODER.decode(ops.beginMarkedContentProps('Span', 'MC0').toBytes()), '/Span /MC0 BDC');
        assert.strictEqual(DECODER.decode(ops.beginMarkedContentProps('P', PdfDict.of({ MCID: PdfNumber.of(3) })).toBytes()), '/P <<\n/MCID 3\n>> BDC');
    });

    it('parses content streams lazily with exact tokenizer end positions', () => {
        const stream = '/P <</MCID 0>> BDC BT /F1 12 Tf (Hello) Tj ET EMC';
        const bytes = ENCODER.encode(stream);
        const parser = new ContentStreamParser(bytes);
        const collected = Iterator.from(parser)
            .map((operation) => ({ operator: operation.operator, end: parser.tokenizer.position }))
            .toArray();

        assert.deepStrictEqual(
            collected.map(({ operator }) => operator),
            ['BDC', 'BT', 'Tf', 'Tj', 'ET', 'EMC'],
        );
        const positions = collected.map(({ end }) => end);
        assert.isTrue(positions.slice(1).every((pos, index) => pos > Array.getUnsafe(positions, index)));
        assert.strictEqual(positions.at(-1), bytes.length);

        const parsed = new ContentStreamParser(bytes).parse();
        assert.strictEqual(parsed.warnings.length, 0);
        assert.strictEqual(parsed.operations.length, 6);
        const [firstOp] = parsed.operations;
        assert.isDefined(firstOp);
        assert.strictEqual(firstOp.operator, 'BDC');
        assert.deepStrictEqual(Option.liftPredicate(firstOp, (op): op is Extract<typeof firstOp, { readonly operands: unknown }> => 'operands' in op).pipe(Option.map(({ operands }) => [operands[0], operands[1]?.type] as const)), Option.some([{ type: 'name', value: 'P' }, 'dict'] as const));
    });
});

describe('Metadata Info/XMP sync, multi-language preservation, claims, and date round-trips', () => {
    it.effect.prop(
        'round-trips arbitrary whole-second UTC timestamps through Info PdfDate and XMP XmpDate',
        { createdSec: EPOCH_SECOND, modifiedSec: EPOCH_SECOND },
        Effect.fnUntraced(function* ({ createdSec, modifiedSec }) {
            const created = DateTime.makeUnsafe(createdSec * 1000);
            const modified = DateTime.makeUnsafe(modifiedSec * 1000);
            const bytes = yield* Fixtures.singlePage('Dated');
            const { properties, dates, xmp } = yield* Document.open(bytes).pipe(
                Effect.tap((doc) => Metadata.write(doc, { info: { CreationDate: created, ModDate: modified } })),
                Effect.flatMap((doc) =>
                    Metadata.read(doc).pipe(
                        Effect.map((read) => ({
                            properties: read,
                            dates: [doc.getTrailer().get('Info', 'CreationDate').asString(), doc.getTrailer().get('Info', 'ModDate').asString()],
                            xmp: DECODER.decode(doc.getTrailer().get('Root', 'Metadata').readStream().asUint8Array()),
                        })),
                    ),
                ),
                Effect.scoped,
            );
            assert.isTrue(Equal.equals(properties.info.CreationDate, created));
            assert.isTrue(Equal.equals(properties.info.ModDate, modified));
            const createdIso = DateTime.toDateUtc(created).toISOString().replace('.000Z', 'Z');
            const modifiedIso = DateTime.toDateUtc(modified).toISOString().replace('.000Z', 'Z');
            assert.deepStrictEqual(
                dates,
                [createdIso, modifiedIso].map((value) => `D:${value.replaceAll(/[-:T]/gu, '')}`),
            );
            assert.include(xmp, `<xmp:CreateDate>${createdIso}</xmp:CreateDate>`);
            assert.include(xmp, `<xmp:ModifyDate>${modifiedIso}</xmp:ModifyDate>`);
        }),
        { arbitrary: { seed: 101, runs: 8 } },
    );

    it.effect(
        'syncs Info and XMP, writes Standard claims with PDF/A extension schemas, and preserves secondary xml:lang entries',
        Effect.fnUntraced(function* () {
            const bytes = yield* Fixtures.singlePage('Metadata test');
            const initialXmp = [
                '<?xpacket begin="\uFEFF" id="W5M0MpCehiHzreSzNTczkc9d"?>',
                '<x:xmpmeta xmlns:x="adobe:ns:meta/">',
                '<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:dc="http://purl.org/dc/elements/1.1/">',
                '<rdf:Description rdf:about="">',
                '<dc:title><rdf:Alt><rdf:li xml:lang="x-default">Old Title</rdf:li><rdf:li xml:lang="fr">Titre Francais</rdf:li></rdf:Alt></dc:title>',
                '</rdf:Description>',
                '</rdf:RDF>',
                '</x:xmpmeta>',
                '<?xpacket end="w"?>',
            ].join('');

            const result = yield* Document.open(bytes).pipe(
                Effect.tap((doc) =>
                    Effect.sync(() => {
                        doc.getTrailer()
                            .get('Root')
                            .put('Metadata', doc.addStream(ENCODER.encode(initialXmp), { Type: 'Metadata', Subtype: 'XML' }));
                    }),
                ),
                Effect.tap((doc) =>
                    Metadata.write(doc, {
                        info: { Title: 'Updated Title', Author: 'Bardia', Subject: 'Spec', Keywords: 'pdf,xmp', Creator: 'Rasm', Producer: 'Rasm PDF', Trapped: 'False' },
                        language: new Intl.Locale('en-US'),
                        displayTitle: true,
                        claims: ['2b', 'ua1'],
                    }),
                ),
                Effect.flatMap((doc) =>
                    Metadata.read(doc).pipe(
                        Effect.map((read) => ({
                            properties: read,
                            xmp: new TextDecoder().decode(doc.getTrailer().get('Root', 'Metadata').readStream().asUint8Array()),
                        })),
                    ),
                ),
                Effect.scoped,
            );

            assert.strictEqual(result.properties.info.Title, 'Updated Title');
            assert.strictEqual(result.properties.info.Author, 'Bardia');
            assert.strictEqual(result.properties.info.Trapped, 'False');
            assert.isTrue(result.properties.displayTitle);
            assert.strictEqual(Option.map(result.properties.language, (loc) => loc.toString()).pipe(Option.getOrUndefined), 'en-US');
            assert.deepStrictEqual(result.properties.claims, ['2b', 'ua1']);
            assert.include(result.xmp, 'Titre Francais');
            assert.include(result.xmp, 'pdfaExtension:schemas');
        }),
    );
});

describe('Attachments /AF relationships and portfolio Collection contracts', () => {
    it.effect(
        'adds, reads, lists with /AF relationship, configures Collection, and cleans up Collection.D on removal',
        Effect.fnUntraced(function* () {
            const bytes = yield* Fixtures.singlePage('Portfolio host');
            const payload = ENCODER.encode('{"spec":true}');
            const created = DateTime.makeUnsafe('2026-05-01T12:00:00Z');

            const outcome = yield* Document.open(bytes).pipe(
                Effect.flatMap((doc) =>
                    Effect.gen(function* () {
                        yield* Attachments.add(doc, {
                            name: 'spec.json',
                            media: new MIMEType('application/json'),
                            bytes: payload,
                            created,
                            modified: created,
                            description: 'Machine schema',
                            relationship: 'Alternative',
                            checksum: true,
                        });
                        const listed = yield* Attachments.list(doc);
                        const readBack = yield* Attachments.read(doc, 'spec.json');
                        const afCountBefore = doc.getTrailer().get('Root', 'AF').length;

                        const badInitial = yield* Attachments.setCollection(doc, Option.some(Attachments.Collection.make({ view: 'Tile', initial: 'missing.json' }))).pipe(Effect.flip);
                        yield* Attachments.setCollection(doc, Option.some(Attachments.Collection.make({ view: 'Tile', initial: 'spec.json' })));
                        const collBefore = yield* Attachments.collection(doc);

                        yield* Attachments.remove(doc, 'spec.json');
                        const collAfter = yield* Attachments.collection(doc);
                        const afNullAfter = doc.getTrailer().get('Root', 'AF').isNull();
                        const listedAfter = yield* Attachments.list(doc);
                        return { listed, readBack, afCountBefore, badInitial, collBefore, collAfter, afNullAfter, listedAfter };
                    }),
                ),
                Effect.scoped,
            );

            assert.strictEqual(outcome.listed.length, 1);
            assert.strictEqual(outcome.listed[0]?.name, 'spec.json');
            assert.strictEqual(Option.map(outcome.listed[0]?.media ?? Option.none(), ({ essence }) => essence).pipe(Option.getOrUndefined), 'application/json');
            assertSome(outcome.listed[0]?.description ?? Option.none(), 'Machine schema');
            assertSome(outcome.listed[0]?.relationship ?? Option.none(), 'Alternative');
            assert.deepStrictEqual(outcome.readBack, payload);
            assert.strictEqual(outcome.afCountBefore, 1);
            assert.isTrue(Cause.isNoSuchElementError(outcome.badInitial));
            assertSome(outcome.collBefore, Attachments.Collection.make({ view: 'Tile', initial: 'spec.json' }));
            assertSome(outcome.collAfter, Attachments.Collection.make({ view: 'Tile' }));
            assert.isTrue(outcome.afNullAfter);
            assert.deepStrictEqual(outcome.listedAfter, []);
        }),
    );
});

describe('Role bijection and Structure read/write/autotag invariants', () => {
    it('decodes and encodes ISO standard roles bijectively', () => {
        const standardNames = ['Document', 'P', 'H', 'Artifact', 'Span'] as const;
        standardNames.forEach((name) => {
            const decoded = Schema.decodeSync(Role.Name)(name);
            assert.deepStrictEqual(decoded, { _tag: 'Standard', type: name });
            assert.strictEqual(Schema.encodeSync(Role.Name)(decoded), name);
        });
        assertNone(Schema.decodeOption(Role.Name)('H0'));
        assertNone(Schema.decodeUnknownOption(Role.Name)('NotARole'));
    });

    it.prop(
        'bijectively decodes and encodes Heading roles H1..H99',
        { level: HEADING_LEVEL },
        ({ level }) => {
            const name: `H${number}` = `H${level}`;
            const decoded = Schema.decodeSync(Role.Name)(name);
            assert.deepStrictEqual(decoded, { _tag: 'Heading', level });
            assert.strictEqual(Schema.encodeSync(Role.Name)(decoded), name);
        },
        { arbitrary: { seed: 404 } },
    );

    it.effect(
        'round-trips Structure tree with ParentTree, RoleMap, IDTree, attributes, optic updates, and refuses invalid duplicates',
        Effect.fnUntraced(function* () {
            const bytes = yield* Fixtures.singlePage('Structured body');
            const tableAttr = Structure.Attribute.make({ owner: 'Table', values: { Scope: Structure.Name.make({ name: 'Column' }), RowSpan: 2 } });
            const customPara = blankElement({ name: 'LeadParagraph', role: Option.some(Role.cases.Standard.make({ type: 'P' })), kids: [Structure.Node.cases.Content.make({ page: 0, mcid: 0, stream: Option.none() })], id: Option.some('lead-1') });
            const heading = blankElement({ name: 'H1', role: Option.some(Role.cases.Heading.make({ level: 1 })), kids: [Structure.Node.cases.Content.make({ page: 0, mcid: 1, stream: Option.none() })], alt: Option.some('Initial alt'), attributes: [tableAttr] });
            const root = blankElement({ name: 'Document', role: Option.some(Role.cases.Standard.make({ type: 'Document' })), kids: [heading, customPara] });

            const [readBack, updatedRoots, dupMcidErr, dupIdErr, conflictRoleErr] = yield* Document.open(bytes).pipe(
                Effect.flatMap((doc) =>
                    Effect.gen(function* () {
                        yield* Structure.write(doc, [root]);
                        const loaded = yield* Structure.read(doc);

                        const updated = Optic.modify(Structure.elements, (els) => els.map((el) => (el.name === 'H1' ? { ...el, alt: Option.some('Revised alt') } : el)))([root]);

                        const dupMcid = yield* Structure.write(doc, [
                            blankElement({
                                name: 'Document',
                                role: Option.some(Role.cases.Standard.make({ type: 'Document' })),
                                kids: [
                                    blankElement({ name: 'P', role: Option.some(Role.cases.Standard.make({ type: 'P' })), kids: [Structure.Node.cases.Content.make({ page: 0, mcid: 0, stream: Option.none() })] }),
                                    blankElement({ name: 'P', role: Option.some(Role.cases.Standard.make({ type: 'P' })), kids: [Structure.Node.cases.Content.make({ page: 0, mcid: 0, stream: Option.none() })] }),
                                ],
                            }),
                        ]).pipe(Effect.flip);

                        const dupId = yield* Structure.write(doc, [
                            blankElement({
                                name: 'Document',
                                role: Option.some(Role.cases.Standard.make({ type: 'Document' })),
                                kids: [blankElement({ name: 'P', role: Option.some(Role.cases.Standard.make({ type: 'P' })), kids: [], id: Option.some('same') }), blankElement({ name: 'P', role: Option.some(Role.cases.Standard.make({ type: 'P' })), kids: [], id: Option.some('same') })],
                            }),
                        ]).pipe(Effect.flip);

                        const conflictRole = yield* Structure.write(doc, [
                            blankElement({
                                name: 'Document',
                                role: Option.some(Role.cases.Standard.make({ type: 'Document' })),
                                kids: [blankElement({ name: 'CustomX', role: Option.some(Role.cases.Standard.make({ type: 'P' })), kids: [] }), blankElement({ name: 'CustomX', role: Option.some(Role.cases.Standard.make({ type: 'Span' })), kids: [] })],
                            }),
                        ]).pipe(Effect.flip);

                        return [loaded, updated, dupMcid, dupId, conflictRole] as const;
                    }),
                ),
                Effect.scoped,
            );

            const readRoot = Option.map(readBack, ([first]) => first);
            assert.strictEqual(Option.map(readRoot, ({ name }) => name).pipe(Option.getOrUndefined), 'Document');
            const kids = Option.map(readRoot, ({ kids: children }) => children.filter(Structure.Node.guards.Element)).pipe(Option.getOrElse(() => []));
            assert.strictEqual(kids.length, 2);
            assertSome(kids[0]?.role ?? Option.none(), Role.cases.Heading.make({ level: 1 }));
            assertSome(kids[0]?.alt ?? Option.none(), 'Initial alt');
            assertSome(kids[1]?.role ?? Option.none(), Role.cases.Standard.make({ type: 'P' }));
            assertSome(kids[1]?.id ?? Option.none(), 'lead-1');
            const firstKid = updatedRoots[0].kids.find(Structure.Node.guards.Element);
            assertSome(firstKid?.alt ?? Option.none(), 'Revised alt');
            assert.deepStrictEqual(
                [dupMcidErr, dupIdErr, conflictRoleErr].map((error) => {
                    assert.instanceOf(error, PdfError);
                    return { reason: error.reason, subject: error.subject };
                }),
                [
                    { reason: { _tag: 'Malformed' }, subject: 'structure marked content 0 on page 1' },
                    { reason: { _tag: 'Malformed' }, subject: 'structure element id same' },
                    { reason: { _tag: 'Malformed' }, subject: 'structure role CustomX' },
                ],
            );
        }),
    );

    it.effect(
        'autotags an untagged page using ContentStreamParser and normalized BDC/BMC operators via fake Recognizer',
        Effect.fnUntraced(function* () {
            const bytes = yield* Fixtures.buildPdf([
                {
                    width: 400,
                    height: 300,
                    lines: [
                        { text: 'Main Heading', x: 40, y: 240, size: 18 },
                        { text: 'Body paragraph text', x: 40, y: 180, size: 12 },
                        { text: 'Page 1 Footer', x: 40, y: 20, size: 9 },
                    ],
                },
            ]);
            const fakeRecognizer = Layer.succeed(Recognizer, {
                recognize: (bitmap) =>
                    Effect.succeed(
                        Recognition.make({
                            width: bitmap.width,
                            height: bitmap.height,
                            rotation: 0,
                            blocks: [
                                Recognition.Block.cases.Heading.make({
                                    level: 3,
                                    lines: [
                                        Recognition.Line.make({
                                            confidence: 0.99,
                                            words: [Recognition.Word.make({ text: 'Main Heading', quad: Quad.fromBox(Box.make({ x: 20, y: 20, width: 300, height: 60 })), confidence: 0.99 })],
                                        }),
                                    ],
                                }),
                                Recognition.Block.cases.Paragraph.make({
                                    lines: [
                                        Recognition.Line.make({
                                            confidence: 0.99,
                                            words: [Recognition.Word.make({ text: 'Body paragraph text', quad: Quad.fromBox(Box.make({ x: 20, y: 90, width: 300, height: 60 })), confidence: 0.99 })],
                                        }),
                                    ],
                                }),
                                Recognition.Block.cases.Artifact.make({
                                    lines: [
                                        Recognition.Line.make({
                                            confidence: 0.99,
                                            words: [Recognition.Word.make({ text: 'Page 1 Footer', quad: Quad.fromBox(Box.make({ x: 20, y: 250, width: 300, height: 45 })), confidence: 0.99 })],
                                        }),
                                    ],
                                }),
                            ],
                        }),
                    ),
            });

            const tagged = yield* Document.open(bytes).pipe(
                Effect.flatMap((doc) =>
                    Structure.autotag(doc, { resolution: 72, languages: [new Intl.Locale('en')] }).pipe(
                        Effect.provide(fakeRecognizer),
                        Effect.zipWith(Structure.read(doc), (res, roots) => ({
                            pages: res.pages,
                            roots,
                            streamText: DECODER.decode(doc.findPage(0).get('Contents').readStream().asUint8Array()),
                        })),
                    ),
                ),
                Effect.scoped,
            );

            assert.deepStrictEqual(tagged.pages, [0]);
            assert.include(tagged.streamText, '/H1 <<\n/MCID 0\n>> BDC');
            assert.include(tagged.streamText, '/Artifact BMC');
            const topKids = Option.map(tagged.roots, ([first]) => first.kids.filter(Structure.Node.guards.Element)).pipe(Option.getOrElse(() => []));
            assert.deepStrictEqual(
                topKids.map(({ name }) => name),
                ['H1', 'P'],
            );
        }),
    );
});

describe('Annotations, Forms, and Navigation contracts', () => {
    it.effect(
        'adds, lists, removes, redacts true text content, stamps, and flattens Annotations',
        Effect.fnUntraced(function* () {
            const bytes = yield* Fixtures.buildPdf([
                {
                    width: 400,
                    height: 300,
                    lines: [
                        { text: 'KEEP_VISIBLE', x: 40, y: 240, size: 14 },
                        { text: 'REDACT_SECRET', x: 40, y: 120, size: 14 },
                    ],
                },
            ]);

            const outcome = yield* Document.open(bytes).pipe(
                Effect.flatMap((doc) =>
                    Effect.gen(function* () {
                        yield* Annotations.add(
                            doc,
                            { page: 0 },
                            Annotations.Annotation.cases.Square.make({
                                rect: Box.make({ x: 10, y: 10, width: 50, height: 30 }),
                                contents: 'Box note',
                                author: 'Reviewer',
                                color: [1, 0, 0],
                                border: { width: 2, style: 'Dashed', dashes: [4, 2] },
                            }),
                        );
                        yield* Annotations.add(
                            doc,
                            { page: 0 },
                            Annotations.Annotation.cases.Line.make({
                                line: [Point.of(20, 20), Point.of(80, 20)],
                                endings: { start: 'Circle', end: 'ClosedArrow' },
                                contents: 'Pointer',
                            }),
                        );
                        const added = yield* Annotations.list(doc, 0);
                        const removedCount = yield* Annotations.remove(doc, 0, ({ _tag }) => _tag === 'Line');
                        const remaining = yield* Annotations.list(doc, 0);

                        yield* Annotations.redact(doc, 0, { areas: [Box.make({ x: 30, y: 155, width: 160, height: 40 })], blackBoxes: true });
                        const afterRedactText = (yield* Text.extract({ document: doc, index: 0 })).text();

                        yield* Annotations.stamp(doc, [0], {
                            content: Annotations.Content.cases.Text.make({ text: 'APPROVED', font: 'Helvetica', size: 18, color: [0, 0.5, 0] }),
                            placement: Box.make({ x: 200, y: 20, width: 140, height: 40 }),
                        });
                        const afterStampText = (yield* Text.extract({ document: doc, index: 0 })).text();

                        yield* Annotations.flatten(doc, { annotations: true });
                        const afterFlatten = yield* Annotations.list(doc, 0);
                        return { added, removedCount, remaining, afterRedactText, afterStampText, afterFlatten };
                    }),
                ),
                Effect.scoped,
            );

            assert.strictEqual(outcome.added.length, 2);
            assert.strictEqual(outcome.removedCount, 1);
            assert.strictEqual(outcome.remaining.length, 1);
            assert.strictEqual(outcome.remaining[0]?._tag, 'Square');
            assert.include(outcome.afterRedactText, 'KEEP_VISIBLE');
            assert.notInclude(outcome.afterRedactText, 'REDACT_SECRET');
            assert.include(outcome.afterStampText, 'APPROVED');
            assert.strictEqual(outcome.afterFlatten.length, 0);
        }),
    );

    it.effect(
        'creates, inspects, validates maxLength on fill, resets, and flattens Forms across field types',
        Effect.fnUntraced(function* () {
            const plain = yield* Fixtures.singlePage('Form page');
            const withFields = yield* Forms.create(plain, [
                Forms.FieldSpec.Text({ name: 'code', maxLength: 5, widgets: [{ page: 0, bounds: Box.make({ x: 40, y: 40, width: 100, height: 24 }) }] }),
                Forms.FieldSpec.Checkbox({ name: 'agree', widgets: [{ page: 0, bounds: Box.make({ x: 40, y: 80, width: 18, height: 18 }) }] }),
                Forms.FieldSpec.Radio({
                    name: 'tier',
                    widgets: [
                        { page: 0, bounds: Box.make({ x: 40, y: 120, width: 18, height: 18 }), option: 'basic' },
                        { page: 0, bounds: Box.make({ x: 80, y: 120, width: 18, height: 18 }), option: 'pro' },
                    ],
                }),
                Forms.FieldSpec.ComboBox({ name: 'country', options: ['US', 'CA'], widgets: [{ page: 0, bounds: Box.make({ x: 40, y: 160, width: 100, height: 24 }) }] }),
            ]);

            const outcome = yield* Document.open(withFields).pipe(
                Effect.flatMap((doc) =>
                    Effect.gen(function* () {
                        const initial = yield* Forms.fields(doc);
                        const tooLong = yield* Forms.fill(doc, { code: '123456' }).pipe(Effect.flip);
                        const missing = yield* Forms.fill(doc, { nonexistent: 'x' }).pipe(Effect.flip);

                        yield* Forms.fill(doc, { code: 'AB12', agree: true, tier: 'pro', country: 'CA' });
                        const filled = yield* Forms.fields(doc);

                        yield* Forms.reset(doc, ['code']);
                        const afterReset = yield* Forms.fields(doc);

                        yield* Forms.flatten(doc);
                        const afterFlatten = yield* Forms.fields(doc);
                        return { initial, tooLong, missing, filled, afterReset, afterFlatten };
                    }),
                ),
                Effect.scoped,
            );

            assert.strictEqual(outcome.initial.length, 4);
            assert.strictEqual(outcome.tooLong._tag, 'SchemaError');
            assert.isTrue(Cause.isNoSuchElementError(outcome.missing));

            const filledCode = outcome.filled.find((f) => f.name === 'code');
            const filledAgree = outcome.filled.find((f) => f.name === 'agree');
            const filledTier = outcome.filled.find((f) => f.name === 'tier');
            const filledCountry = outcome.filled.find((f) => f.name === 'country');
            assert.isTrue(filledCode !== undefined && Forms.Field.guards.Text(filledCode) && filledCode.value === 'AB12');
            assert.isTrue(filledAgree !== undefined && Forms.Field.guards.Checkbox(filledAgree) && filledAgree.checked);
            assert.isTrue(filledTier !== undefined && Forms.Field.guards.Radio(filledTier) && Option.contains(filledTier.selected, 'pro'));
            assert.isTrue(filledCountry !== undefined && Forms.Field.guards.ComboBox(filledCountry) && Option.contains(filledCountry.selected, 'CA'));

            const resetCode = outcome.afterReset.find((f) => f.name === 'code');
            assert.isTrue(resetCode !== undefined && Forms.Field.guards.Text(resetCode) && resetCode.value === '');
            assert.strictEqual(outcome.afterFlatten.length, 0);
        }),
    );

    it.effect(
        'round-trips nested Navigation outlines, page labels with duplicate start rejection, and internal/external links',
        Effect.fnUntraced(function* () {
            const bytes = yield* Fixtures.buildPdf([{}, {}]);
            const outcome = yield* Document.open(bytes).pipe(
                Effect.flatMap((doc) =>
                    Effect.gen(function* () {
                        const tree = [
                            Navigation.Item.make({
                                title: 'Part I',
                                target: Navigation.Target.cases.Internal.make({ page: 0, view: Navigation.View.cases.Fit.make({}) }),
                                open: true,
                                children: [
                                    Navigation.Item.make({
                                        title: 'External Ref',
                                        target: Navigation.Target.cases.External.make({ uri: new URL('https://example.org/docs') }),
                                        open: false,
                                        children: [],
                                    }),
                                ],
                            }),
                        ];
                        yield* Navigation.setOutline(doc, tree);
                        const readOutline = yield* Navigation.outline(doc);

                        const dupLabels = yield* Navigation.setLabels(doc, [Navigation.Range.make({ start: 0, style: 'Decimal' }), Navigation.Range.make({ start: 0, style: 'RomanLower' })]).pipe(Effect.flip);

                        yield* Navigation.setLabels(doc, [Navigation.Range.make({ start: 0, style: 'RomanLower', prefix: 'p-' }), Navigation.Range.make({ start: 1, style: 'Decimal', first: 5 })]);
                        const readLabels = yield* Navigation.labels(doc);

                        yield* Navigation.link(doc, 0, {
                            bounds: Box.make({ x: 20, y: 20, width: 80, height: 20 }),
                            target: Navigation.Target.cases.Internal.make({ page: 1, view: Navigation.View.cases.Fit.make({}) }),
                        });
                        yield* Navigation.link(doc, 0, {
                            bounds: Box.make({ x: 20, y: 60, width: 80, height: 20 }),
                            target: Navigation.Target.cases.External.make({ uri: new URL('https://example.com') }),
                        });
                        const readLinks = yield* Navigation.links(doc, 0);
                        return { readOutline, dupLabels, readLabels, readLinks };
                    }),
                ),
                Effect.scoped,
            );

            assert.strictEqual(outcome.readOutline.length, 1);
            assert.strictEqual(outcome.readOutline[0]?.title, 'Part I');
            assert.strictEqual(outcome.readOutline[0]?.children[0]?.title, 'External Ref');
            assert.strictEqual(outcome.dupLabels._tag, 'SchemaError');
            assert.deepStrictEqual(outcome.readLabels, [Navigation.Range.make({ start: 0, style: 'RomanLower', prefix: 'p-' }), Navigation.Range.make({ start: 1, style: 'Decimal', first: 5 })]);
            assert.strictEqual(outcome.readLinks.length, 2);
        }),
    );
});
