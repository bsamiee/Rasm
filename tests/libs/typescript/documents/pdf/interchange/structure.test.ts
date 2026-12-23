import { assert, describe, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { Document } from '@rasm/pdf/document';
import { PdfError } from '@rasm/pdf/errors';
import { Annotations } from '@rasm/pdf/interactive/annotations';
import { Role } from '@rasm/pdf/interchange/role';
import { Structure, StructureElement } from '@rasm/pdf/interchange/structure';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { Box } from '@rasm/vector/primitives/box';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Effect, Optic, Option, Schema } from 'effect';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [FIXTURES] ------------------------------------------------------------------------

const standard = (type: (typeof Role.cases.Standard.Type)['type']) => Role.cases.Standard.make({ type });

const element = (name: string, role: Role, kids: readonly (typeof Structure.Node.Type)[], rest: Partial<StructureElement> = {}) =>
    StructureElement.make({ name, role: Option.some(role), kids, namespace: Option.none(), title: Option.none(), alt: Option.none(), actualText: Option.none(), expansion: Option.none(), language: Option.none(), id: Option.none(), attributes: [], ...rest });

const marked = (mcid: number, page = 0) => Structure.Node.cases.Content.make({ page, mcid, stream: Option.none() });

// --- [TESTS] ---------------------------------------------------------------------------

describe('structure roles', () => {
    it.prop('spells heading levels as H and their number', { level: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)) }, ({ level }) => {
        const heading = Role.cases.Heading.make({ level });
        assertSome(Schema.decodeOption(Role.Name)(`H${level}`), heading);
        assertSome(Schema.encodeOption(Role.Name)(heading), `H${level}`);
    });

    it('reads H alone as the unnumbered heading', () => {
        assert.deepStrictEqual(Schema.decodeOption(Role.Name)('H'), Option.some(standard('H')));
    });

    it.for(['H0', 'H-1', 'H1.5', 'Unknown'])('refuses %s', (name) => {
        assert.isTrue(Option.isNone(Schema.decodeUnknownOption(Role.Name)(name)));
    });
});

describe('structure tree', () => {
    it.effect(
        'reads back the tree it writes',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            assertNone(yield* Structure.read(document));
            yield* Annotations.add(document, { page: 0 }, Annotations.Annotation.cases.Text.make({ rect: Box.make({ x: 20, y: 20, width: 20, height: 20 }), contents: 'Note' }));
            const root = element('Document', standard('Document'), [
                element('Lead', standard('P'), [marked(0)], { id: Option.some('lead-1'), alt: Option.some('Opening') }),
                element('Callout', standard('Aside'), [marked(1)], { namespace: Option.some('https://example.org/ns') }),
                element('TH', standard('TH'), [Structure.Node.cases.Object.make({ page: 0, object: document.findPage(0).get('Annots', 0).asIndirect() })], { attributes: [Structure.Attribute.make({ owner: 'Table', values: { Scope: Structure.Name.make({ name: 'Column' }), ColSpan: 2 } })] }),
            ]);
            yield* Structure.write(document, [root]);
            const bytes = yield* Document.save(document);
            const read = yield* qpdf(bytes);
            assertSome(yield* Document.open(bytes).pipe(Effect.flatMap((saved) => Structure.read(saved))), [root]);
            assert.deepStrictEqual([read('trailer', '/Root', '/MarkInfo', '/Marked'), read('trailer', '/Root', '/StructTreeRoot', '/RoleMap', '/Lead'), read('pages', 0, 'object', '/Tabs')], [true, '/P', '/S']);
        }),
    );

    it('changes elements through an optic over the whole tree', () => {
        const [root] = Optic.modify(Structure.elements, (elements) => elements.map((held) => ({ ...held, title: Option.some(held.name) })))([element('Document', standard('Document'), [element('Sect', standard('Sect'), [marked(0), element('P', standard('P'), [marked(1)])])])]);
        assert.deepStrictEqual(root, element('Document', standard('Document'), [element('Sect', standard('Sect'), [marked(0), element('P', standard('P'), [marked(1)], { title: Option.some('P') })], { title: Option.some('Sect') })], { title: Option.some('Document') }));
    });

    it.effect.each([
        { name: 'marked content owned twice', kids: [element('P', standard('P'), [marked(0)]), element('P', standard('P'), [marked(0)])], expected: 'structure marked content 0 on page 1' },
        { name: 'an element id used twice', kids: [element('P', standard('P'), [], { id: Option.some('same') }), element('P', standard('P'), [], { id: Option.some('same') })], expected: 'structure element id same' },
        { name: 'a name mapped to two roles', kids: [element('Boxed', standard('P'), []), element('Boxed', standard('Aside'), [])], expected: 'structure role Boxed' },
    ])(
        'refuses $name',
        Effect.fnUntraced(function* ({ kids, expected }) {
            const document = yield* Document.open(yield* samplePdf({}));
            const error = yield* Structure.write(document, [element('Document', standard('Document'), kids)]).pipe(Effect.flip);
            assert.instanceOf(error, PdfError);
            assert.deepStrictEqual([error.reason, error.subject], [{ _tag: 'Malformed' }, expected]);
        }),
    );

    it.effect(
        'refuses a standard name carrying another role and content on a page the document lacks',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            const refusals = yield* Effect.forEach([element('P', Role.cases.Heading.make({ level: 1 }), []), element('P', standard('P'), [marked(0, 1)])], (root) => Effect.flip(Structure.write(document, [root])));
            assert.deepStrictEqual(
                refusals.map(({ _tag }) => _tag),
                ['PdfError', 'NoSuchElementError'],
            );
        }),
    );

    it.effect(
        'reads a tree whose element holds itself',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            const root = document.addObject({ Type: 'StructTreeRoot' });
            const held = document.addObject({ Type: 'StructElem', S: 'Document', P: root });
            held.put('K', [held]);
            root.put('K', [held]);
            document.getTrailer().get('Root').put('StructTreeRoot', root);
            assertSome(yield* Structure.read(document), [element('Document', standard('Document'), [])]);
        }),
    );

    it.effect(
        'tags an untagged page by its recognized blocks, with heading levels that skip none',
        Effect.fnUntraced(function* () {
            const line = (text: string, row: number) => [Recognition.Line.make({ confidence: 1, words: [Recognition.Word.make({ text, confidence: 1, quad: Quad.fromBox(Box.make({ x: 60, y: 58 + 24 * row, width: 300, height: 20 })) })] })] as const;
            const recognizer = {
                recognize: () =>
                    Effect.succeed(
                        Recognition.make({
                            width: 612,
                            height: 792,
                            rotation: 0,
                            blocks: [
                                Recognition.Block.cases.Heading.make({ level: 4, lines: line('Title', 0) }),
                                Recognition.Block.cases.Heading.make({ level: 6, lines: line('Section', 1) }),
                                Recognition.Block.cases.Paragraph.make({ lines: line('Body', 2) }),
                                Recognition.Block.cases.Artifact.make({ lines: line('Footer', 3) }),
                            ],
                        }),
                    ),
            };
            const autotag = (document: Parameters<typeof Structure.autotag>[0]) => Structure.autotag(document, { resolution: 72, languages: [new Intl.Locale('en')] }).pipe(Effect.provideService(Recognizer, recognizer));
            const document = yield* Document.open(yield* samplePdf({ lines: ['Title', 'Section', 'Body', 'Footer'] }));
            const passes = [yield* autotag(document), yield* autotag(document)];
            assert.deepStrictEqual(passes, [{ pages: [0] }, { pages: [] }]);
            assertSome(yield* Structure.read(document), [element('Document', standard('Document'), [element('H1', Role.cases.Heading.make({ level: 1 }), [marked(0)]), element('H2', Role.cases.Heading.make({ level: 2 }), [marked(1)]), element('P', standard('P'), [marked(2)])])]);
            const bytes = yield* Document.save(document);
            yield* qpdf(bytes);
            const content = new TextDecoder('latin1').decode(document.findPage(0).get('Contents').readStream().asUint8Array());
            assert.deepStrictEqual(
                Array.fromIterable(content.matchAll(/\/(?<tag>\w+)\s+(?:<<\s*\/MCID\s+(?<mcid>\d+)\s*>>\s*BDC|BMC)/gv)).map(({ groups }) => [groups?.['tag'], groups?.['mcid']]),
                [
                    ['H1', '0'],
                    ['H2', '1'],
                    ['P', '2'],
                    ['Artifact', undefined],
                ],
            );
        }),
    );

    it.effect(
        'refuses to tag a page whose marked content never opens',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            document.findPage(0).put('Contents', document.addStream(new TextEncoder().encode('EMC'), {}));
            const error = yield* Structure.autotag(document, { resolution: 72, languages: [new Intl.Locale('en')] }).pipe(Effect.provideService(Recognizer, { recognize: () => Effect.die('recognition must not start') }), Effect.flip);
            assert.instanceOf(error, PdfError);
            assert.deepStrictEqual(error.reason, { _tag: 'Malformed' });
        }),
    );
});
