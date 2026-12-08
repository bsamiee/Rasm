import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Array, Codegen, Effect, FileSystem, Match, Order, Record, Result, Schema, Struct } from 'effect';
import { FetchHttpClient, HttpClient } from 'effect/http';
import { type DefaultTreeAdapterTypes, defaultTreeAdapter, parseFragment } from 'parse5';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SOURCE = {
    tables: 'https://raw.githubusercontent.com/w3c/mathml-core/41fc7bb115190397debcdfe00512759cf9c354b2/tables/',
    files: { entries: 'operator-dictionary.html', categories: 'operator-dictionary-compact.html', inline: 'inline-axis-operators.txt', italic: 'mathvariants-italic.html' },
    properties: ['stretchy', 'symmetric', 'largeop', 'movablelimits'],
    fallback: 'Default',
    mac: 'https://www.unicode.org/Public/MAPPINGS/VENDORS/APPLE/',
    scripts: ['ROMAN', 'ICELAND', 'TURKISH', 'CROATIAN', 'CENTEURO', 'ROMANIAN', 'GREEK', 'CYRILLIC', 'JAPANESE', 'CHINTRAD', 'KOREAN', 'CHINSIMP'],
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Em = Schema.Union([Schema.TemplateLiteralParser([Schema.FiniteFromString, 'em']), Schema.TemplateLiteralParser([Schema.FiniteFromString])]);
class Row extends Schema.Opaque<Row>()(Schema.Struct({ form: Schema.String, lspace: Em, rspace: Em, properties: Schema.String })) {}
const Operator = Row.mapFields(Struct.assign({ content: Schema.String }));
const Category = Row.mapFields(Struct.assign({ category: Schema.String }));
const Mapping = Schema.Struct({ original: Schema.String, italic: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const divider = (label: string) => `// --- [${label}] `.padEnd(90, '-');

const render = (fragments: readonly Codegen.Fragment[]) => new Codegen.Module().add(Codegen.join(fragments, '\n\n')).print();

const codePoints = (text: string) =>
    text
        .matchAll(/(?<=U\+)[\dA-F]+/gu)
        .map(([hex]) => Number.parseInt(hex, 16))
        .toArray();

const character = (text: string) => String.fromCodePoint(...codePoints(text));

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

const entry = ({ lspace: [lspace], rspace: [rspace], properties }: Row) => ({ lspace, rspace, ...Record.fromIterableWith(SOURCE.properties, (property) => [property, properties.split(' ').includes(property)] as const) });

const fetched = (url: URL) => HttpClient.get(url).pipe(Effect.flatMap(Struct.get('text')));

const table = <Fields extends Schema.Struct.Fields>(file: keyof typeof SOURCE.files, row: Schema.Struct<Fields>) =>
    fetched(new URL(SOURCE.files[file], SOURCE.tables)).pipe(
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const main = Effect.gen(function* () {
    const [fs, entries, categories, inline, italic, scripts] = yield* Effect.all(
        [
            FileSystem.FileSystem,
            table('entries', Operator),
            table('categories', Category),
            fetched(new URL(SOURCE.files.inline, SOURCE.tables)),
            table('italic', Mapping),
            Effect.forEach(SOURCE.scripts, (name) => Effect.map(fetched(new URL(`${name}.TXT`, SOURCE.mac)), (mapping) => ({ name, mapping })), { concurrency: 'unbounded' }),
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
                divider('TYPES'),
                `type Entry = { ${Record.collect(fallback, (field, value) => `readonly ${field}: ${typeof value};`).join(' ')} };`,
                divider('CONSTANTS'),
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
                divider('EXPORTS'),
                'export { OperatorDictionary };',
            ]),
            'text/italic-mappings.ts': render([
                divider('CONSTANTS'),
                `const ItalicMappings: ReadonlyMap<string, string> = new Map([\n${italic.map((row) => `    [${Codegen.literal(character(row.original))}, ${Codegen.literal(character(row.italic))}],`).join('\n')}\n]);`,
                divider('EXPORTS'),
                'export { ItalicMappings };',
            ]),
            'font/mac-encodings.ts': render([
                divider('CONSTANTS'),
                `const MacEncodings: { readonly [script in ${SOURCE.scripts.map(Codegen.literal).join(' | ')}]: { readonly characters: string; readonly leads: ReadonlySet<number> } } = {\n${scripts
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
                divider('EXPORTS'),
                'export { MacEncodings };',
            ]),
        }),
        ([file, module]) => fs.writeFileString(file, module),
        { concurrency: 'unbounded', discard: true },
    );
});

runMain(main.pipe(Effect.provide([FetchHttpClient.layer, layer])));
