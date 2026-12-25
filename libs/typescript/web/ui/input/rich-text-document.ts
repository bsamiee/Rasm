import { Array, Formatter, Match, Option, Record } from 'effect';
import { Markdown } from 'effect/ui/html';
import { type Attrs, type Mark, type Node, Schema } from 'prosemirror-model';

// --- [SCHEMA] --------------------------------------------------------------------------

const readLink = (element: HTMLElement) => {
    const url = element.getAttribute('href') ?? '';
    return Markdown.isAllowedUrl(url) ? { url, title: element.getAttribute('title') } : false;
};

const readAttribute = ({ attrs }: { readonly attrs: Attrs }, name: string): unknown => attrs[name];

const schema = new Schema({
    nodes: {
        doc: { content: 'block+' },
        Paragraph: { group: 'block', content: 'inline*', parseDOM: [{ tag: 'p' }], toDOM: () => ['p', { dir: 'auto' }, 0] },
        Heading: { group: 'block', content: 'inline*', defining: true, attrs: { level: { default: 2 } }, parseDOM: [1, 2, 3, 4, 5, 6].map((level) => ({ tag: `h${level}`, attrs: { level } })), toDOM: (node) => [`h${Formatter.format(readAttribute(node, 'level'))}`, { dir: 'auto' }, 0] },
        Blockquote: { group: 'block', content: 'block+', defining: true, parseDOM: [{ tag: 'blockquote' }], toDOM: () => ['blockquote', 0] },
        List: {
            group: 'block',
            content: 'ListItem+',
            attrs: { isOrdered: { default: false }, startNumber: { default: null } },
            parseDOM: [
                { tag: 'ul', attrs: { isOrdered: false } },
                { tag: 'ol', getAttrs: (element) => ({ isOrdered: true, startNumber: element instanceof HTMLOListElement ? element.start : null }) },
            ],
            toDOM: (node) => [readAttribute(node, 'isOrdered') === true ? 'ol' : 'ul', { start: readAttribute(node, 'startNumber') }, 0],
        },
        ListItem: { content: 'block+', defining: true, attrs: { checked: { default: null } }, parseDOM: [{ tag: 'li' }], toDOM: (node) => ['li', { 'data-checked': readAttribute(node, 'checked') }, 0] },
        CodeBlock: { group: 'block', content: 'text*', marks: '', code: true, defining: true, attrs: { language: { default: null }, meta: { default: null } }, parseDOM: [{ tag: 'pre', preserveWhitespace: 'full' }], toDOM: () => ['pre', { dir: 'ltr' }, ['code', 0]] },
        ThematicBreak: { group: 'block', parseDOM: [{ tag: 'hr' }], toDOM: () => ['hr'] },
        UnsupportedBlock: { group: 'block', atom: true, attrs: { block: {}, label: {} }, toDOM: (node) => ['div', { class: 'part-InputRichText-unsupported' }, readAttribute(node, 'label')] },
        text: { group: 'inline' },
        HardBreak: { group: 'inline', inline: true, selectable: false, parseDOM: [{ tag: 'br' }], toDOM: () => ['br'] },
        UnsupportedInline: { group: 'inline', inline: true, atom: true, attrs: { inline: {}, label: {} }, toDOM: (node) => ['span', { class: 'part-InputRichText-unsupported' }, readAttribute(node, 'label')] },
    },
    marks: {
        Link: { attrs: { url: {}, title: { default: null } }, inclusive: false, parseDOM: [{ tag: 'a[href]', getAttrs: readLink }], toDOM: (mark) => ['a', { href: readAttribute(mark, 'url'), title: readAttribute(mark, 'title') }, 0] },
        InlineIsland: { attrs: { name: { default: 'underline' }, attributes: { default: {} } }, excludes: '', parseDOM: [{ tag: 'u' }], toDOM: (mark) => (readAttribute(mark, 'name') === 'underline' ? ['u', 0] : ['span', { 'data-island': readAttribute(mark, 'name') }, 0]) },
        Strong: { parseDOM: [{ tag: 'strong' }, { tag: 'b' }], toDOM: () => ['strong', 0] },
        Emphasis: { parseDOM: [{ tag: 'em' }, { tag: 'i' }], toDOM: () => ['em', 0] },
        Strikethrough: { parseDOM: [{ tag: 's' }, { tag: 'del' }], toDOM: () => ['s', 0] },
        InlineCode: { parseDOM: [{ tag: 'code' }], toDOM: () => ['code', { dir: 'ltr' }, 0] },
    },
});

const { nodes, marks } = schema;

// --- [MARKDOWN_TO_NODES] ---------------------------------------------------------------

const createText = (value: string, activeMarks: readonly Mark[]) => (value === '' ? [] : [schema.text(value, activeMarks)]);

const createInlineNodes = (content: readonly Markdown.InlineEncoded[], activeMarks: readonly Mark[] = []): readonly Node[] =>
    content.flatMap((inline) =>
        Match.valueTags(inline, {
            Text: ({ value }) => createText(value, activeMarks),
            InlineCode: ({ value }) => createText(value, [...activeMarks, marks.InlineCode.create()]),
            HardBreak: () => [nodes.HardBreak.create()],
            Image: (image) => [nodes.UnsupportedInline.create({ inline: image, label: image.alt })],
            Strong: (strong) => createInlineNodes(strong.content, [...activeMarks, marks.Strong.create()]),
            Emphasis: (emphasis) => createInlineNodes(emphasis.content, [...activeMarks, marks.Emphasis.create()]),
            Strikethrough: (strikethrough) => createInlineNodes(strikethrough.content, [...activeMarks, marks.Strikethrough.create()]),
            Link: ({ url, title, content: linkContent }) => createInlineNodes(linkContent, [...activeMarks, marks.Link.create({ url, title })]),
            InlineIsland: (island) => (Array.isReadonlyArrayEmpty(island.content) ? [nodes.UnsupportedInline.create({ inline: island, label: island.name })] : createInlineNodes(island.content, [...activeMarks, marks.InlineIsland.create({ name: island.name, attributes: island.attributes })])),
        }),
    );

const createBlockNodes = (blocks: readonly Markdown.BlockEncoded[]): readonly Node[] => (blocks.length === 0 ? [nodes.Paragraph.create()] : blocks.map(createBlockNode));

const createBlockNode = (block: Markdown.BlockEncoded): Node =>
    Match.valueTags(block, {
        Paragraph: ({ content }) => nodes.Paragraph.create(null, createInlineNodes(content)),
        Heading: ({ level, content }) => nodes.Heading.create({ level }, createInlineNodes(content)),
        Blockquote: ({ blocks }) => nodes.Blockquote.create(null, createBlockNodes(blocks)),
        List: ({ isOrdered, startNumber, items }) =>
            nodes.List.create(
                { isOrdered, startNumber },
                items.map(({ checked, blocks }) => nodes.ListItem.create({ checked }, createBlockNodes(blocks))),
            ),
        CodeBlock: ({ language, meta, value }) => nodes.CodeBlock.create({ language, meta }, createText(value, [])),
        ThematicBreak: () => nodes.ThematicBreak.create(),
        Table: (table) => nodes.UnsupportedBlock.create({ block: table, label: table.headerRow.cells.map(({ content }) => nodes.Paragraph.create(null, createInlineNodes(content)).textContent).join(' | ') }),
        Island: (island) => nodes.UnsupportedBlock.create({ block: island, label: island.name }),
    });

// --- [NODES_TO_MARKDOWN] ---------------------------------------------------------------

const wrappingMarks = [marks.Link, marks.InlineIsland, marks.Strong, marks.Emphasis, marks.Strikethrough];

const readLeaf = (node: Node): unknown => {
    const textTag = marks.InlineCode.isInSet(node.marks) === undefined ? 'Text' : 'InlineCode';
    const leaf = node.isText ? { _tag: textTag, value: node.text } : { _tag: node.type.name };
    return node.type === nodes.UnsupportedInline ? readAttribute(node, 'inline') : leaf;
};

const readInlines = (leaves: readonly Node[], [markType, ...innerMarkTypes] = wrappingMarks): readonly unknown[] =>
    markType === undefined
        ? leaves.map(readLeaf)
        : Array.chop(leaves, (remaining) => {
              const mark = markType.isInSet(remaining[0].marks);
              const markedLeaves = Array.takeWhile(remaining, (leaf) => (mark === undefined ? markType.isInSet(leaf.marks) === undefined : mark.isInSet(leaf.marks)));
              const content = readInlines(markedLeaves, innerMarkTypes);
              return [mark === undefined ? content : [{ _tag: markType.name, ...mark.attrs, content }], remaining.slice(markedLeaves.length)] as const;
          }).flat();

const readContent = ({ children }: Node) => ({ content: readInlines(children) });

const readBlocks = ({ children }: Node) => ({ blocks: children.map(readBlock) });

const childFields = { Paragraph: readContent, Heading: readContent, Blockquote: readBlocks, ListItem: readBlocks, List: ({ children }: Node) => ({ items: children.map(readBlock) }), CodeBlock: ({ textContent }: Node) => ({ value: textContent }), ThematicBreak: () => ({}) } satisfies {
    readonly [Name in keyof typeof nodes]?: (node: Node) => object;
};

const readBlock = (node: Node): unknown => (node.type === nodes.UnsupportedBlock ? readAttribute(node, 'block') : { _tag: node.type.name, ...node.attrs, ...Option.match(Record.get<string, (block: Node) => object>(childFields, node.type.name), { onNone: () => ({}), onSome: (readFields) => readFields(node) }) });

const isEmpty = ({ childCount, firstChild }: Node) => childCount === 1 && firstChild?.type === nodes.Paragraph && firstChild.content.size === 0;

// --- [COMPOSITION] ---------------------------------------------------------------------

const RichTextDocument = {
    schema,
    isEmpty,
    fromMarkdown: (document: Markdown.Document): Node => nodes.doc.create(null, createBlockNodes(Markdown.encodeDocument(document).blocks)),
    toMarkdown: (doc: Node): Markdown.Document => Markdown.decodeDocument({ blocks: isEmpty(doc) ? [] : doc.children.map(readBlock) }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { RichTextDocument };
