import { assert, describe, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { PdfDocument } from '@rasm/pdf/document';
import { Annotation } from '@rasm/pdf/interactive/annotation';
import { Role } from '@rasm/pdf/interchange/role';
import { StructureElement } from '@rasm/pdf/interchange/structure-element';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Optic, Option } from 'effect';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [FIXTURES] ------------------------------------------------------------------------

const element = StructureElement.of;

const markedContent = (mcid: number, page = 0) => StructureElement.Content.make({ page, mcid, stream: Option.none() });

// --- [TESTS] ---------------------------------------------------------------------------

describe('structure tree', () => {
    it.effect(
        'reads back the tree it writes',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            assertNone(yield* StructureElement.read(document));
            yield* Effect.flatMap(document.page(0), (page) => Annotation.add(page, Annotation.cases.Text.make({ rect: Box.make({ x: 20, y: 20, width: 20, height: 20 }), contents: 'Note' })));
            const note = yield* document.use('note', (pdf) => pdf.findPage(0).get('Annots', 0).asIndirect());
            const root = element('Document', [
                element('P', [markedContent(0)], { name: 'Lead', id: Option.some('lead-1'), alt: Option.some('Opening') }),
                element('Aside', [markedContent(1)], { name: 'Callout', namespace: Option.some('https://example.org/ns') }),
                element('TH', [StructureElement.Referenced.make({ page: 0, object: note })], {
                    attributes: [StructureElement.Attribute.make({ owner: 'Table', values: { Scope: StructureElement.Name.make({ name: 'Column' }), ColSpan: 2, Headers: ['lead-1', StructureElement.Dictionary.make({ entries: { Depth: true } })] } })],
                }),
            ]);
            yield* StructureElement.write(document, [root]);
            const bytes = yield* document.save();
            const read = yield* readWithQpdf(bytes);
            assertSome(yield* Effect.flatMap(PdfDocument.open(bytes), StructureElement.read), [root]);
            assert.deepStrictEqual([read('trailer', '/Root', '/MarkInfo', '/Marked'), read('trailer', '/Root', '/StructTreeRoot', '/RoleMap', '/Lead'), read('pages', 0, 'object', '/Tabs')], [true, '/P', '/S']);
        }),
    );

    it('changes elements through an optic over the whole tree', () => {
        const [root] = Optic.modify(StructureElement.elements, (elements) => elements.map((item) => ({ ...item, title: Option.some(item.name) })))([element('Document', [element('Sect', [markedContent(0), element('P', [markedContent(1)])])])]);
        const titled = (name: 'Document' | 'Sect' | 'P', kids: Parameters<typeof element>[1]) => element(name, kids, { title: Option.some(name) });
        assert.deepStrictEqual(root, titled('Document', [titled('Sect', [markedContent(0), titled('P', [markedContent(1)])])]));
    });

    it.effect(
        'resolves a name through the role maps of its namespace, and leaves names that map to each other without a role',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            yield* document.use('tree', (pdf) => {
                const namespace = pdf.addObject({ Type: 'Namespace', NS: pdf.newString('https://example.org/ns') });
                const standard = pdf.addObject({ Type: 'Namespace', NS: pdf.newString('http://iso.org/pdf2/ssn') });
                namespace.put('RoleMapNS', { Callout: ['Aside', standard], Lead: 'Opening' });
                const root = pdf.addObject({ Type: 'StructTreeRoot', RoleMap: { Opening: 'P', Left: 'Right', Right: 'Left' } });
                const place = (name: string, entries: object) => pdf.addObject({ Type: 'StructElem', S: name, P: root, ...entries });
                root.put('K', [place('Callout', { NS: namespace }), place('Lead', { NS: namespace }), place('P', { NS: namespace }), place('Left', {})]);
                pdf.getTrailer().get('Root').put('StructTreeRoot', root);
            });
            const roots = Option.getOrThrow(yield* StructureElement.read(document));
            assert.deepStrictEqual(
                roots.map(({ name, role }) => [name, Option.getOrUndefined(role)]),
                [
                    ['Callout', 'Aside'],
                    ['Lead', 'P'],
                    ['P', undefined],
                    ['Left', undefined],
                ],
            );
        }),
    );

    it.effect.each([
        { name: 'marked content owned twice', kids: [element('P', [markedContent(0)]), element('P', [markedContent(0)])], expected: ['Invalid', 'structure marked content 0 on page 1'] },
        { name: 'an element id used twice', kids: [element('P', [], { id: Option.some('same') }), element('P', [], { id: Option.some('same') })], expected: ['Invalid', 'structure element id same'] },
        { name: 'a name mapped to two roles', kids: [element('P', [], { name: 'Boxed' }), element('Aside', [], { name: 'Boxed' })], expected: ['Invalid', 'structure role Boxed'] },
        { name: 'a standard name carrying another role', kids: [element('H1', [], { name: 'P' })], expected: ['Invalid', 'structure role P'] },
        { name: 'content on a page the document lacks', kids: [element('P', [markedContent(0, 1)])], expected: ['Missing', 'page index 1 of 1 pages'] },
    ])(
        'refuses $name and leaves the document untagged',
        Effect.fnUntraced(function* ({ kids, expected }) {
            const document = yield* samplePdf({});
            const { reason, subject } = yield* Effect.flip(StructureElement.write(document, [element('Document', kids)]));
            assert.deepStrictEqual([[reason._tag, subject], yield* StructureElement.read(document)], [expected, Option.none()]);
        }),
    );

    it.effect(
        'reads a tree whose element holds itself, and the level of numbered headings alone',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            yield* document.use('tree', (pdf) => {
                const root = pdf.addObject({ Type: 'StructTreeRoot' });
                const parent = pdf.addObject({ Type: 'StructElem', S: 'Document', P: root });
                const kids = ['H', 'H7', 'H12', 'H0', 'H1.5'].map((name) => pdf.addObject({ Type: 'StructElem', S: name, P: parent }));
                parent.put('K', [parent, ...kids]);
                root.put('K', [parent]);
                pdf.getTrailer().get('Root').put('StructTreeRoot', root);
            });
            const [root] = Option.getOrThrow(yield* StructureElement.read(document));
            assert.deepStrictEqual(
                StructureElement.elementsOf(root.kids).map(({ name, role }) => [name, Option.getOrUndefined(role), Option.getOrUndefined(Role.level(name))]),
                [
                    ['H', 'H', undefined],
                    ['H7', 'H7', 7],
                    ['H12', 'H12', 12],
                    ['H0', undefined, undefined],
                    ['H1.5', undefined, undefined],
                ],
            );
        }),
    );
});
