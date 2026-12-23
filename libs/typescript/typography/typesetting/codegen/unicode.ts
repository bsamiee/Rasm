import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Array, Codegen, Effect, FileSystem, Match, Order, Path, Record, Result, Schema, Stdio, Struct } from 'effect';
import { type DefaultTreeAdapterTypes, defaultTreeAdapter, parseFragment } from 'parse5';

// --- [VALUES] --------------------------------------------------------------------------

const SOURCE = { files: { entries: 'operator-dictionary.html', categories: 'operator-dictionary-compact.html', inline: 'inline-axis-operators.txt', italic: 'mathvariants-italic.html' }, properties: ['stretchy', 'symmetric', 'largeop', 'movablelimits'], fallback: 'Default' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Em = Schema.Union([Schema.TemplateLiteralParser([Schema.FiniteFromString, 'em']), Schema.TemplateLiteralParser([Schema.FiniteFromString])]);
const Row = Schema.Struct({ form: Schema.String, lspace: Em, rspace: Em, properties: Schema.String });
const Operator = Row.mapFields(Struct.assign({ content: Schema.String }));
const Category = Row.mapFields(Struct.assign({ category: Schema.String }));
const Mapping = Schema.Struct({ original: Schema.String, italic: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const render = (fragments: readonly Codegen.Fragment[]) => new Codegen.Module().add(Codegen.join(fragments, '\n\n')).print();

const codePoints = (text: string) =>
    text
        .matchAll(/(?<=U\+)[\dA-F]+/gv)
        .map(([hex]) => Number.parseInt(hex, 16))
        .toArray();

const character = (text: string) => String.fromCodePoint(...codePoints(text));

const descendants = (node: DefaultTreeAdapterTypes.ParentNode): readonly DefaultTreeAdapterTypes.Element[] => defaultTreeAdapter.getChildNodes(node).flatMap((child) => (defaultTreeAdapter.isElementNode(child) ? [child, ...descendants(child)] : []));

const text = (node: DefaultTreeAdapterTypes.ParentNode): string => defaultTreeAdapter.getChildNodes(node).map(childText).join('');

const childText = Match.type<DefaultTreeAdapterTypes.ChildNode>().pipe(
    Match.when(defaultTreeAdapter.isTextNode, defaultTreeAdapter.getTextNodeContent),
    Match.when(defaultTreeAdapter.isElementNode, text),
    Match.orElse(() => ''),
);

const entry = ({ lspace: [lspace], rspace: [rspace], properties }: typeof Row.Type) => ({ lspace, rspace, ...Record.fromIterableWith(SOURCE.properties, (property) => [property, properties.split(' ').includes(property)] as const) });

const decodeArguments = Schema.decodeUnknownEffect(Schema.Tuple([Schema.NonEmptyString, Schema.NonEmptyString]));

const table = <Fields extends Schema.Struct.Fields>(file: string, row: Schema.Struct<Fields>) =>
    FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(
        Effect.flatMap((html) =>
            Effect.fromOption(
                Array.findFirst(
                    descendants(parseFragment(html))
                        .filter((element) => defaultTreeAdapter.getTagName(element) === 'table')
                        .map((found) =>
                            descendants(found)
                                .filter((element) => defaultTreeAdapter.getTagName(element) === 'tr')
                                .map((tr) => defaultTreeAdapter.getChildNodes(tr).filter(defaultTreeAdapter.isElementNode).map(text))
                                .filter(Array.isArrayNonEmpty<string>),
                        )
                        .filter(Array.isArrayNonEmpty),
                    (rows) => Struct.keys(row.fields).every((field) => Array.headNonEmpty(rows).some((name) => name.toLowerCase() === field)),
                ),
            ),
        ),
        Effect.flatMap((rows) =>
            Effect.forEach(Array.tailNonEmpty(rows), (cells) =>
                Schema.decodeUnknownEffect(row)(
                    Record.fromEntries(
                        Array.zip(
                            Array.headNonEmpty(rows).map((name) => name.toLowerCase()),
                            cells,
                        ),
                    ),
                ),
            ),
        ),
    );

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const main = Effect.gen(function* () {
    const [fs, path, [folder, product]] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Stdio.Stdio.use(({ args }) => Effect.flatMap(args, decodeArguments))]);
    const mappings = path.join(product, 'apple-mappings');
    const files = Record.map(SOURCE.files, (name) => path.join(product, 'mathml-core', 'tables', name));
    const [entries, categories, inline, italic, scripts] = yield* Effect.all(
        [
            table(files.entries, Operator),
            table(files.categories, Category),
            fs.readFileString(files.inline),
            table(files.italic, Mapping),
            Effect.flatMap(
                fs.readDirectory(mappings),
                Effect.forEach((file) => Effect.map(fs.readFileString(path.join(mappings, file)), (mapping) => ({ name: path.parse(file).name, mapping })), { concurrency: 'unbounded' }),
            ),
        ],
        { concurrency: 'unbounded' },
    );
    const fallback = entry(yield* Effect.fromOption(Array.findFirst(categories, ({ category }) => category === SOURCE.fallback)));
    const record = (fields: typeof fallback) =>
        Codegen.code`{ ${Codegen.join(
            Record.collect(fields, (field, value) => `${field}: ${Codegen.literal(value)}`),
            ', ',
        )} }`;
    yield* Effect.forEach(
        Record.toEntries({
            'composition/operator-dictionary.ts': render([
                `type Entry = { ${Record.collect(fallback, (field, value) => `readonly ${field}: ${typeof value};`).join(' ')} };`,
                Codegen.code`const OperatorDictionary: { readonly entries: { readonly [content: string]: { readonly [form in ${Array.dedupe(entries.map(Struct.get('form')))
                    .toSorted(Order.String)
                    .map(Codegen.literal)
                    .join(' | ')}]?: Entry } }; readonly fallback: Entry; readonly inline: ReadonlySet<number> } = {\n    entries: {\n${Codegen.join(
                    Record.collect(
                        Array.groupBy(entries, ({ content }) => character(content)),
                        (content, held) =>
                            Codegen.code`        ${Codegen.propertyKey(content)}: { ${Codegen.join(
                                held.map((row) => Codegen.code`${row.form}: ${record(entry(row))}`),
                                ', ',
                            )} },`,
                    ),
                    '\n',
                )}\n    },\n    fallback: ${record(fallback)},\n    inline: new Set([${codePoints(inline).join(', ')}]),\n};`,
                'export { OperatorDictionary };',
            ]),
            'text/italic-mappings.ts': render([`const ItalicMappings: ReadonlyMap<string, string> = new Map([\n${italic.map((row) => `    [${Codegen.literal(character(row.original))}, ${Codegen.literal(character(row.italic))}],`).join('\n')}\n]);`, 'export { ItalicMappings };']),
            'font/mac-encodings.ts': render([
                `const MacEncodings: { readonly [script in ${scripts.map(({ name }) => Codegen.literal(name)).join(' | ')}]: { readonly characters: string; readonly leads: ReadonlySet<number> } } = {\n${scripts
                    .map(({ name, mapping }) => {
                        const [leads, singles] = Array.partition(
                            mapping
                                .split('\n')
                                .filter((line) => line.startsWith('0x'))
                                .map((line) => line.split('\t').map((field) => Number.parseInt(field, 16))),
                            ([code = 0, point = 0]) => (code > 0xff ? Result.succeed(code >> 8) : Result.fail([code, String.fromCodePoint(point)] as const)),
                        );
                        const characters = new Map(singles);
                        return `    ${name}: { characters: ${Codegen.literal(Array.makeBy(0x1_00, (code) => characters.get(code) ?? String.fromCharCode(code)).join(''))}, leads: new Set([${Array.dedupe(leads).join(', ')}]) },`;
                    })
                    .join('\n')}\n};`,
                'export { MacEncodings };',
            ]),
        }),
        ([name, module]) => {
            const file = path.join(folder, name);
            return Effect.andThen(fs.makeDirectory(path.dirname(file), { recursive: true }), fs.writeFileString(file, module));
        },
        { concurrency: 'unbounded', discard: true },
    );
});

runMain(main.pipe(Effect.provide(layer)));
