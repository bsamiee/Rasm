import { Declaration } from '@rasm/object-model/declaration';
import { DeclarationCatalog } from '@rasm/object-model/declaration-catalog';
import { Array, Effect, Match, Option, Predicate, Record, Schema } from 'effect';
import { type EncodingError, Yaml } from 'effect/encoding';
import { type Markdown, MarkdownParser } from 'effect/ui/html';

// --- [VALUES] --------------------------------------------------------------------------

const COMPONENT = /^<\/?[A-Z][^>]*>$/gmv;
const CONSTRUCTOR_CALL = /\bnew\s+(?:\w+\.)*(?<name>\w+)\(/gv;
const LABEL_LINE = /^(?<label>Returns|Since):(?<value>.*)$/gmv;
const OPTIONAL = /(?:^|\.\s+)(?:An o|O)ptional\b/v;
const PAGE = /^---\r?\n(?<frontMatter>.*?)\r?\n---\r?\n(?<markdown>.*)$/sv;

const HEADERS = { name: 'Name', type: 'Type', description: 'Description' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Cells = { name: Schema.String, type: Declaration.TrimmedText, description: Declaration.TrimmedText };

const Page = Schema.Struct({
    frontMatter: Schema.Struct({ title: Schema.String, description: Schema.OptionFromOptionalKey(Schema.String) }),
    fields: Schema.Struct({ ...Cells, readonly: Schema.Literals(['R', 'RW']).transform([true, false]), version: Declaration.TrimmedText }).pipe(Schema.encodeKeys({ ...HEADERS, readonly: 'Access', version: 'Min Version' }), Schema.Array),
    methods: Schema.Struct({ ...Cells, version: Declaration.TrimmedText, parameters: Schema.Struct(Cells).pipe(Schema.encodeKeys(HEADERS), Schema.Array) }).pipe(Schema.encodeKeys({ type: 'Returns', version: 'Since' }), Schema.Array),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const readAfterEffectsDeclarations: (pages: readonly string[]) => Effect.Effect<DeclarationCatalog, EncodingError.EncodingError | Schema.SchemaError> = Effect.fnUntraced(function* (pages) {
    const documented = pages.map(readPage).filter(({ fields, methods }) => fields.length + methods.length > 0);
    const classes = yield* Effect.forEach(documented, ({ frontMatter, ...members }) => Effect.flatMap(Effect.fromResult(Yaml.parse(frontMatter)), (matter) => decodePage({ frontMatter: matter, ...members })));
    const constructed = new Set(pages.flatMap((page) => Array.fromIterable(page.matchAll(CONSTRUCTOR_CALL)).map(({ groups }) => groups?.['name'])));
    return DeclarationCatalog.of(
        classes.map(({ frontMatter: { title, description }, fields, methods }) =>
            Declaration.cases.Class.make({
                name: title,
                description,
                parents: [],
                constructible: constructed.has(title),
                fields: fields.map((field) => Declaration.Field.make(field)),
                methods: methods.map(({ parameters, ...method }) => Declaration.Method.make({ ...method, parameters: parameters.map((parameter) => Declaration.Parameter.make({ ...parameter, optional: Option.exists(parameter.description, (text) => OPTIONAL.test(text)) })) })),
            }),
        ),
    );
});

const decodePage = Schema.decodeUnknownEffect(Page);

const readPage = (page: string) => {
    const { frontMatter = '', markdown = '' } = PAGE.exec(page)?.groups ?? {};
    const sections = Array.chop(MarkdownParser.parseMarkdownLenient(markdown.replaceAll(COMPONENT, '')).document.blocks, ([head, ...rest]) => {
        const [body, after] = Array.span(rest, Predicate.not(isSection));
        return [isSection(head) ? [{ level: head.level, name: textOf(head.content).trim(), body }] : [], after] as const;
    }).flat();
    return { frontMatter, fields: sections.filter(({ level, name }) => level === 2 && name === 'Properties').flatMap(({ body }) => readTableRows(body)), methods: sections.filter(({ level }) => level === 3).map(({ name, body }) => readMethod(name, body)) };
};

const readMethod = (name: string, body: readonly Markdown.Block[]) => {
    const text = body.flatMap((block) => (block._tag === 'Paragraph' ? [textOf(block.content)] : [])).join('\n');
    const labels = Array.fromIterable(text.matchAll(LABEL_LINE)).map(({ groups: { label = '', value = '' } = {} }) => [label, value] as const);
    return { Returns: '', Since: '', ...Record.fromEntries(labels), name, description: text.replaceAll(LABEL_LINE, ''), parameters: readTableRows(body) };
};

const readTableRows = (blocks: readonly Markdown.Block[]) => blocks.flatMap((block) => (block._tag === 'Table' ? block.bodyRows.map(({ cells }) => Record.fromEntries(Array.zipWith(block.headerRow.cells, cells, (head, cell) => [textOf(head.content), textOf(cell.content)] as const))) : []));

const isSection = (block: Markdown.Block): block is Markdown.Heading => block._tag === 'Heading' && block.level <= 3;

const textOf = (content: readonly Markdown.Inline[]): string => content.map(inlineText).join('');

const inlineText = Match.type<Markdown.Inline>().pipe(
    Match.tag('Text', 'InlineCode', ({ value }) => value),
    Match.tag('Image', ({ alt }) => alt),
    Match.tag('HardBreak', () => '\n'),
    Match.orElse(({ content }) => textOf(content)),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { readAfterEffectsDeclarations };
