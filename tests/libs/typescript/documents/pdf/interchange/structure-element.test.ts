import { assert, describe, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { PdfDocument } from '@rasm/pdf/document';
import { Annotation } from '@rasm/pdf/interactive/annotation';
import { StructureElement } from '@rasm/pdf/interchange/structure-element';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Optic, Option, Struct } from 'effect';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [FIXTURES] ------------------------------------------------------------------------

const element = StructureElement.of;

const marked = (mcid: number, page = 0) => StructureElement.Content.make({ page, mcid, stream: Option.none() });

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
                element('P', [marked(0)], { name: 'Lead', id: Option.some('lead-1'), alt: Option.some('Opening') }),
                element('Aside', [marked(1)], { name: 'Callout', namespace: Option.some('https://example.org/ns') }),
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
        const [root] = Optic.modify(StructureElement.elements, (elements) => elements.map((held) => ({ ...held, title: Option.some(held.name) })))([element('Document', [element('Sect', [marked(0), element('P', [marked(1)])])])]);
        const titled = (name: 'Document' | 'Sect' | 'P', kids: Parameters<typeof element>[1]) => element(name, kids, { title: Option.some(name) });
        assert.deepStrictEqual(root, titled('Document', [titled('Sect', [marked(0), titled('P', [marked(1)])])]));
    });

    it.effect.each([
        { name: 'marked content owned twice', kids: [element('P', [marked(0)]), element('P', [marked(0)])], expected: ['Invalid', 'structure marked content 0 on page 1'] },
        { name: 'an element id used twice', kids: [element('P', [], { id: Option.some('same') }), element('P', [], { id: Option.some('same') })], expected: ['Invalid', 'structure element id same'] },
        { name: 'a name mapped to two roles', kids: [element('P', [], { name: 'Boxed' }), element('Aside', [], { name: 'Boxed' })], expected: ['Invalid', 'structure role Boxed'] },
        { name: 'a standard name carrying another role', kids: [element('H1', [], { name: 'P' })], expected: ['Invalid', 'structure role P'] },
        { name: 'content on a page the document lacks', kids: [element('P', [marked(0, 1)])], expected: ['Missing', 'page index 1 of 1 pages'] },
    ])(
        'refuses $name and leaves the document untagged',
        Effect.fnUntraced(function* ({ kids, expected }) {
            const document = yield* samplePdf({});
            const { reason, subject } = yield* Effect.flip(StructureElement.write(document, [element('Document', kids)]));
            assert.deepStrictEqual([[reason._tag, subject], yield* StructureElement.read(document)], [expected, Option.none()]);
        }),
    );

    it.effect(
        'reads a tree whose element holds itself, and numbered headings alone as headings',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            yield* document.use('tree', (pdf) => {
                const root = pdf.addObject({ Type: 'StructTreeRoot' });
                const held = pdf.addObject({ Type: 'StructElem', S: 'Document', P: root });
                const kids = ['H', 'H7', 'H0', 'H1.5'].map((name) => pdf.addObject({ Type: 'StructElem', S: name, P: held }));
                held.put('K', [held, ...kids]);
                root.put('K', [held]);
                pdf.getTrailer().get('Root').put('StructTreeRoot', root);
            });
            const [root] = Option.getOrThrow(yield* StructureElement.read(document));
            assert.deepStrictEqual(StructureElement.elementsOf(root.kids).map(Struct.pick(['name', 'role'])), [
                { name: 'H', role: Option.some('H') },
                { name: 'H7', role: Option.some('H7') },
                { name: 'H0', role: Option.none() },
                { name: 'H1.5', role: Option.none() },
            ]);
        }),
    );
});
