import { Declaration } from '@rasm/object-model/declaration';
import { Array, Codegen, Effect, FileSystem, Match, Option, Path, Record, Result, Schema, SchemaGetter, String, Struct } from 'effect';
import { Yaml } from 'effect/encoding';
import { type Markdown, MarkdownParser } from 'effect/ui/html';

// --- [VALUES] --------------------------------------------------------------------------

const LABELED = /^(?<label>Returns|Since):(?<value>.*)$/sv;
const PAGE = /^---\n(?<matter>.*?)\n---\n(?<markdown>.*)$/sv;

// --- [TYPES] ---------------------------------------------------------------------------

const Cell = Schema.Trim.pipe(Schema.decodeTo(Schema.Option(Schema.String), { decode: SchemaGetter.transform(Option.liftPredicate(String.isNonEmpty)), encode: SchemaGetter.forbiddenEncoding }));
const Parameter = Schema.Struct({ name: Schema.String, type: Cell, description: Cell });
const Field = Parameter.mapFields(Struct.assign({ readonly: Schema.Literals(['R', 'RW']).transform([true, false]), version: Cell }));
const HEADERS = { name: 'Name', type: 'Type', description: 'Description' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMatter = Schema.decodeUnknownEffect(Schema.Struct({ title: Schema.String, description: Schema.OptionFromOptionalKey(Schema.String) }));
const decodeFields = Schema.decodeUnknownEffect(Schema.Array(Field.pipe(Schema.encodeKeys({ ...HEADERS, readonly: 'Access', version: 'Min Version' }))));
const decodeParameters = Schema.decodeUnknownEffect(Schema.Array(Parameter.pipe(Schema.encodeKeys(HEADERS))));
const encodeClasses = Schema.encodeEffect(Schema.fromJsonString(Schema.Array(Declaration.cases.Class)));

const textOf = (content: readonly Markdown.Inline[]): string => content.map(inlineText).join('');
const inlineText = Match.type<Markdown.Inline>().pipe(
    Match.tag('Text', 'InlineCode', ({ value }) => value),
    Match.tag('Image', ({ alt }) => alt),
    Match.tag('HardBreak', () => '\n'),
    Match.orElse(({ content }) => textOf(content)),
);
const rowsOf = (blocks: readonly Markdown.Block[]) => blocks.filter((block) => block._tag === 'Table').flatMap(({ headerRow, bodyRows }) => bodyRows.map(({ cells }) => Record.fromIterableWith(Array.zip(headerRow.cells, cells), ([head, cell]) => [textOf(head.content), textOf(cell.content)] as const)));
const readMethod = Effect.fnUntraced(function* (name: string, body: readonly Markdown.Block[]) {
    const paragraphs = body.filter((block) => block._tag === 'Paragraph').map(({ content }) => textOf(content).trim());
    const [labeled, prose] = Array.partition(paragraphs, (text) => {
        const { label, value = '' } = LABELED.exec(text)?.groups ?? {};
        return label === undefined ? Result.fail(text) : Result.succeed([label, value.trim()] as const);
    });
    const labels = Record.fromEntries(labeled);
    return Declaration.Method.make({ name, type: Record.get(labels, 'Returns'), version: Record.get(labels, 'Since'), description: Option.liftPredicate(prose.join('\n'), String.isNonEmpty), parameters: Array.map(yield* decodeParameters(rowsOf(body)), (row) => Declaration.Parameter.make(row)) });
});
const readPage = Effect.fnUntraced(function* (page: string) {
    const { matter = '', markdown = '' } = PAGE.exec(page)?.groups ?? {};
    const { title, description } = yield* Yaml.parse(matter).pipe(Effect.fromResult, Effect.flatMap(decodeMatter));
    const sections = Array.chop(MarkdownParser.parseMarkdownLenient(markdown.replaceAll('<HorizontalLine />', '')).document.blocks, ([head, ...rest]) => {
        const [body, after] = Array.span(rest, (block) => block._tag !== 'Heading' || block.level > 3);
        return [{ level: head._tag === 'Heading' ? head.level : 0, name: head._tag === 'Heading' ? textOf(head.content).trim() : '', body }, after] as const;
    });
    const [fields, methods] = yield* Effect.all([
        decodeFields(sections.filter(({ level, name }) => level === 2 && name === 'Properties').flatMap(({ body }) => rowsOf(body))),
        Effect.forEach(
            sections.filter(({ level }) => level === 3),
            ({ name, body }) => readMethod(name, body),
        ),
    ]);
    return Declaration.cases.Class.make({ name: title, description, parents: [], constructible: false, fields: Array.map(fields, (row) => Declaration.Field.make(row)), methods });
});

const reference = Effect.fnUntraced(function* ({ pages }: { readonly pages: string }) {
    const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const root = path.join(pages, 'after-effects-api');
    const classes = yield* Effect.forEach(Array.filter(yield* files.readDirectory(root), String.endsWith('.md')), (page) => Effect.flatMap(files.readFileString(path.join(root, page)), readPage), { concurrency: 'unbounded' });
    return { 'reference.js': `const reference = ${Codegen.literal(yield* encodeClasses(classes.filter(({ fields, methods }) => fields.length + methods.length > 0)))};\n\nexport { reference };\n`, 'reference.d.ts': 'declare const reference: string;\n\nexport { reference };\n' };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default { dist: { sources: { pages: { package: 'aftereffects-reference', inputs: ['aftereffectsReference'], system: 'x86_64-linux' } }, make: reference } };
