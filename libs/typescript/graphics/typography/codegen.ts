import { Array, Codegen, Console, Effect, Match, Order, Record, Schema, Struct } from 'effect';
import { FetchHttpClient, HttpClient } from 'effect/http';
import { type DefaultTreeAdapterTypes, defaultTreeAdapter, parseFragment } from 'parse5';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SOURCE = {
    tables: 'https://raw.githubusercontent.com/w3c/mathml-core/41fc7bb115190397debcdfe00512759cf9c354b2/tables/',
    figures: {
        entries: { file: 'operator-dictionary.html', id: 'operator-dictionary-table' },
        categories: { file: 'operator-dictionary-compact.html', id: 'operator-dictionary-categories-values' },
    },
    inline: 'inline-axis-operators.txt',
    properties: ['stretchy', 'symmetric', 'largeop', 'movablelimits'],
    fallback: 'Default',
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Em = Schema.Union([Schema.TemplateLiteralParser([Schema.FiniteFromString, 'em']), Schema.TemplateLiteralParser([Schema.FiniteFromString])]);
const Row = Schema.Struct({ form: Schema.String, lspace: Em, rspace: Em, properties: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const divider = (label: string) => `// --- [${label}] `.padEnd(90, '-');

const codePoints = (text: string) =>
    text
        .matchAll(/(?<=U\+)[\dA-F]+/gu)
        .map(([hex]) => Number.parseInt(hex, 16))
        .toArray();

const descendants = (node: DefaultTreeAdapterTypes.ParentNode): readonly DefaultTreeAdapterTypes.Element[] => defaultTreeAdapter.getChildNodes(node).flatMap((child) => (defaultTreeAdapter.isElementNode(child) ? [child, ...descendants(child)] : []));

const text = (node: DefaultTreeAdapterTypes.ParentNode): string =>
    defaultTreeAdapter
        .getChildNodes(node)
        .map(
            Match.type<DefaultTreeAdapterTypes.ChildNode>().pipe(
                Match.when(defaultTreeAdapter.isTextNode, defaultTreeAdapter.getTextNodeContent),
                Match.when(defaultTreeAdapter.isElementNode, text),
                Match.orElse(() => ''),
            ),
        )
        .join('');

const fetched = (file: string) => HttpClient.get(new URL(file, SOURCE.tables)).pipe(Effect.flatMap(Struct.get('text')));

const figure = ({ file, id }: (typeof SOURCE.figures)[keyof typeof SOURCE.figures]) =>
    fetched(file).pipe(
        Effect.flatMap((html) => Effect.fromOption(Array.findFirst(descendants(parseFragment(html)), (element) => defaultTreeAdapter.getAttrList(element).some((attribute) => attribute.name === 'id' && attribute.value === id)))),
        Effect.map((table) =>
            descendants(table)
                .filter((element) => defaultTreeAdapter.getTagName(element) === 'tr')
                .map((row) => defaultTreeAdapter.getChildNodes(row).filter(defaultTreeAdapter.isElementNode).map(text))
                .filter(Array.isArrayNonEmpty<string>),
        ),
        Effect.flatMap((rows) =>
            Effect.fromOption(Array.head(rows)).pipe(
                Effect.flatMap((header) =>
                    Effect.forEach(Array.drop(rows, 1), (cells) =>
                        Schema.decodeUnknownEffect(Row)(
                            Record.fromEntries(
                                Array.zip(
                                    header.map((name) => name.toLowerCase()),
                                    cells,
                                ),
                            ),
                        ).pipe(Effect.map(({ form, lspace: [lspace], rspace: [rspace], properties }) => ({ label: Array.headNonEmpty(cells), form, entry: { lspace, rspace, ...Record.fromIterableWith(SOURCE.properties, (property) => [property, properties.split(' ').includes(property)] as const) } }))),
                    ),
                ),
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const main = Effect.gen(function* () {
    const [entries, categories, inline] = yield* Effect.all([figure(SOURCE.figures.entries), figure(SOURCE.figures.categories), fetched(SOURCE.inline)], { concurrency: 'unbounded' });
    const fallback = yield* Effect.fromOption(Array.findFirst(categories, ({ label }) => label === SOURCE.fallback));
    const record = (entry: typeof fallback.entry) =>
        Codegen.code`{ ${Codegen.join(
            Record.collect(entry, (field, value) => `${field}: ${Codegen.literal(value)}`),
            ', ',
        )} }`;
    yield* Console.log(
        new Codegen.Module()
            .add(
                Codegen.join(
                    [
                        divider('TYPES'),
                        `type Entry = { ${Record.collect(fallback.entry, (field, value) => `readonly ${field}: ${typeof value};`).join(' ')} };`,
                        divider('CONSTANTS'),
                        Codegen.code`const OperatorDictionary: { readonly entries: { readonly [content: string]: { readonly [form in ${Array.dedupe(entries.map(Struct.get('form')))
                            .toSorted(Order.String)
                            .map(Codegen.literal)
                            .join(' | ')}]?: Entry } }; readonly fallback: Entry; readonly inline: ReadonlySet<number> } = {\n    entries: {\n${Codegen.join(
                            Record.collect(
                                Array.groupBy(entries, ({ label }) => String.fromCodePoint(...codePoints(label))),
                                (content, held) =>
                                    Codegen.code`        ${Codegen.propertyKey(content)}: { ${Codegen.join(
                                        held.map(({ form, entry }) => Codegen.code`${form}: ${record(entry)}`),
                                        ', ',
                                    )} },`,
                            ),
                            '\n',
                        )}\n    },\n    fallback: ${record(fallback.entry)},\n    inline: new Set([${codePoints(inline).join(', ')}]),\n};`,
                        divider('EXPORTS'),
                        'export { OperatorDictionary };',
                    ],
                    '\n\n',
                ),
            )
            .print(),
    );
});

await Effect.runPromise(main.pipe(Effect.provide(FetchHttpClient.layer)));
