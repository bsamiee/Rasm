import { join, parse } from 'node:path';
import { Array, Cause, Codegen, Effect, FileSystem, Function, Match, Option, Order, Predicate, Record, Result, Schema, Stream, Struct } from 'effect';
import { Xml, Yaml } from 'effect/encoding';
import type { PatternData } from 'justif/hyphenate/liang';
import { type DefaultTreeAdapterTypes, defaultTreeAdapter, parseFragment } from 'parse5';

// --- [VALUES] --------------------------------------------------------------------------

const HYPHENATION = { folders: { patterns: 'hyph-utf8/tex/generic/hyph-utf8/patterns/txt', headers: 'hyph-utf8/tex/generic/hyph-utf8/patterns/tex', mappings: 'collaboration/source/conversion-to-xml/org/tug/texhyphen' }, headerEnds: [String.raw`\patterns`, '='.repeat(42)] } as const;
const OPERATOR_PROPERTIES = ['stretchy', 'symmetric', 'largeop', 'movablelimits'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [HYPHENATION]

const PatternFile = Schema.TemplateLiteralParser(['hyph-', Schema.String, '.pat.txt']);
const Minimums = Schema.Struct({ left: Schema.Natural, right: Schema.Natural });
const Header = Schema.Struct({ hyphenmins: Schema.Struct({ typesetting: Schema.optionalKey(Minimums), generation: Schema.optionalKey(Minimums) }) });
const CodeMapping = Schema.Struct({ code: Schema.String, 'fop-code': Schema.String });
const PatternJson = Schema.fromJsonString(Schema.Struct({ packed: Schema.String, exceptions: Schema.optionalKey(Schema.String), leftmin: Schema.Natural, rightmin: Schema.Natural, locale: Schema.optionalKey(Schema.String) }));

// --- [UNICODE]

const Em = Schema.Union([Schema.TemplateLiteralParser([Schema.FiniteFromString, 'em']), Schema.TemplateLiteralParser([Schema.FiniteFromString])]);
const Row = Schema.Struct({ form: Schema.String, lspace: Em, rspace: Em, properties: Schema.String });
const Operator = Row.mapFields(Struct.assign({ content: Schema.String }));
const Category = Row.mapFields(Struct.assign({ category: Schema.String }));
const Mapping = Schema.Struct({ original: Schema.String, italic: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const render = (fragments: readonly Codegen.Fragment[]) => new Codegen.Module().add(Codegen.join(fragments, '\n\n')).print();

const read = (...at: readonly [folder: string, ...names: readonly string[]]) => FileSystem.FileSystem.use((fs) => fs.readFileString(join(...at)));

// --- [HYPHENATION]

const words = (text: string) => text.split(/\s+/v).filter((word) => word.length > 0);

const canonical = (tag: string) => Effect.try({ try: () => new Intl.Locale(tag).toString(), catch: (cause) => new Cause.UnknownError(cause, `${tag} is not a BCP 47 language tag`) });

const decodePatternFile = Schema.decodeUnknownResult(PatternFile);
const decodeHeader = Schema.decodeUnknownEffect(Header);
const decodeCodeMapping = Schema.decodeUnknownEffect(CodeMapping);
const encodePattern = Schema.encodeEffect(PatternJson);

const hyphenation = Effect.fnUntraced(function* ({ data }: { readonly data: string }) {
    const fs = yield* FileSystem.FileSystem;
    const at = (kind: keyof typeof HYPHENATION.folders, ...name: readonly string[]) => join(data, 'tex-hyphen', HYPHENATION.folders[kind], ...name);
    const tags = Array.sort(
        Array.filterMap(yield* fs.readDirectory(at('patterns')), (name) => decodePatternFile(name)).map(([, tag]) => tag),
        Order.String,
    );
    const sources = yield* Effect.forEach(
        tags,
        Effect.fnUntraced(function* (tag) {
            const [key, patterns, exceptions, { left, right }] = yield* Effect.all(
                [
                    canonical(tag),
                    fs.readFileString(at('patterns', `hyph-${tag}.pat.txt`)),
                    Effect.when(fs.readFileString(at('patterns', `hyph-${tag}.hyp.txt`)), fs.exists(at('patterns', `hyph-${tag}.hyp.txt`))),
                    fs.readFileString(at('headers', `hyph-${tag}.tex`)).pipe(
                        Effect.flatMap((tex) =>
                            Effect.fromResult(
                                Yaml.parse(
                                    Array.takeWhile(tex.split('\n'), (line) => !HYPHENATION.headerEnds.some((end) => line.includes(end)))
                                        .map((line) => line.replace(/^% /v, '').replace(/%.*/v, ''))
                                        .join('\n'),
                                ),
                            ),
                        ),
                        Effect.flatMap(decodeHeader),
                        Effect.flatMap(({ hyphenmins: { typesetting, generation } }) => Effect.fromOption(Option.fromUndefinedOr(typesetting).pipe(Option.orElse(() => Option.fromUndefinedOr(generation))))),
                    ),
                ],
                { concurrency: 'unbounded' },
            );
            const cased = new Set(`${patterns}${Option.getOrElse(exceptions, () => '')}`).values().some((character) => {
                const upper = character.toLocaleUpperCase(key);
                return upper.toLocaleLowerCase(key) !== upper.toLowerCase();
            });
            const [, packed] = Array.mapAccum(Array.sort(words(patterns), Order.String), '', (previous, pattern) => {
                const shared = Math.sumPrecise(Array.takeWhile(Array.zip(Array.fromIterable(previous), Array.fromIterable(pattern)), ([held, next]) => held === next).map(([held]) => held.length));
                return [pattern, `${String.fromCharCode(48 + shared)}${pattern.slice(shared)}`];
            });
            return { tag, key, hyphens: { packed: packed.join(' '), ...Option.match(exceptions, { onNone: () => ({}), onSome: (text) => ({ exceptions: words(text).join(' ') }) }), leftmin: left, rightmin: right, ...(cased && { locale: key }) } satisfies PatternData };
        }),
        { concurrency: 'unbounded' },
    );
    const chosen = yield* Effect.forEach(Record.toEntries(Array.groupBy(sources, Struct.get('key'))), ([key, group]) =>
        Effect.fromOption(Array.findFirst(group, ({ tag }) => group.length === 1 || tag.toLowerCase() === key.toLowerCase())).pipe(Effect.mapError(() => new Cause.UnknownError(group, `${group.map(Struct.get('tag')).join(', ')} canonicalize to ${key} and none is spelled ${key}`))),
    );
    const keys = new Map(chosen.map(({ tag, key }) => [tag, key]));
    const taken = new Set(keys.values());
    const named = yield* fs.readFileString(at('mappings', 'codemapping.xml')).pipe(
        Effect.flatMap((xml) => Stream.make(xml).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.pipeThroughChannel(Xml.elements(['code-mappings', 'code-mapping'])), Stream.runCollect)),
        Effect.flatMap(Effect.forEach(({ attributes }) => decodeCodeMapping(attributes))),
        Effect.flatMap(
            Effect.filterMapEffect(
                Effect.fnUntraced(function* ({ code, 'fop-code': fop }) {
                    const alias = yield* fop.length === 0 ? Effect.succeedNone : Effect.asSome(canonical(fop.replaceAll('_', '-')));
                    return Option.all({ key: alias, target: Option.fromUndefinedOr(keys.get(code)) }).pipe(
                        Option.filter(({ key }) => !taken.has(key)),
                        Result.fromOption(Function.constVoid),
                    );
                }),
            ),
        ),
    );
    const aliases = yield* Effect.forEach(Record.toEntries(Array.groupBy(named, Struct.get('key'))), ([key, group]) => {
        const targets = Array.dedupe(group.map(Struct.get('target')));
        return Predicate.isTupleOf(targets, 1) ? Effect.succeed({ key, target: targets[0] }) : Effect.fail(new Cause.UnknownError(group, `${key} names ${targets.join(' and ')}`));
    });
    const tables = yield* Effect.forEach(chosen, ({ key, hyphens }) => Effect.map(encodePattern(hyphens), (json) => [`tables/${key}.json`, json] as const));
    const languages = render([
        Codegen.code`const languages = {\n${Codegen.join(
            Array.sortWith([...chosen.map(({ key }) => ({ key, target: key })), ...aliases], Struct.get('key'), Order.String).map(({ key, target }) => Codegen.code`    ${Codegen.propertyKey(key)}: () => import(${Codegen.literal(`#/hyphenation/tables/${target}.json`)}, { with: { type: 'json' } }),`),
            '\n',
        )}\n} as const;`,
        'export { languages };',
    ]);
    yield* Effect.annotateLogs(Effect.logInfo('wrote tex-hyphen pattern tables'), {
        languages: chosen.length,
        aliases: Record.fromIterableWith(aliases, ({ key, target }) => [key, target]),
        dropped: Array.difference(tags, chosen.map(Struct.get('tag'))),
        locales: chosen.flatMap(({ hyphens }) => (Predicate.hasProperty(hyphens, 'locale') ? [hyphens.locale] : [])),
    });
    return { ...Record.fromEntries(tables), 'languages.ts': languages };
});

// --- [UNICODE]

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

const entry = ({ lspace: [lspace], rspace: [rspace], properties }: typeof Row.Type) => ({ lspace, rspace, ...Record.fromIterableWith(OPERATOR_PROPERTIES, (property) => [property, properties.split(' ').includes(property)] as const) });

const table = <Fields extends Schema.Struct.Fields>(data: string, file: string, row: Schema.Struct<Fields>) =>
    read(data, 'mathml-core', 'tables', file).pipe(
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

const operatorDictionary = Effect.fnUntraced(function* ({ data }: { readonly data: string }) {
    const [entries, categories, inline] = yield* Effect.all([table(data, 'operator-dictionary.html', Operator), table(data, 'operator-dictionary-compact.html', Category), read(data, 'mathml-core', 'tables', 'inline-axis-operators.txt')], { concurrency: 'unbounded' });
    const fallback = entry(yield* Effect.fromOption(Array.findFirst(categories, ({ category }) => category === 'Default')));
    const record = (fields: typeof fallback) =>
        Codegen.code`{ ${Codegen.join(
            Record.collect(fields, (field, value) => `${field}: ${Codegen.literal(value)}`),
            ', ',
        )} }`;
    return render([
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
    ]);
});

const italicMappings = Effect.fnUntraced(function* ({ data }: { readonly data: string }) {
    const italic = yield* table(data, 'mathvariants-italic.html', Mapping);
    return render([`const ItalicMappings: ReadonlyMap<string, string> = new Map([\n${italic.map((row) => `    [${Codegen.literal(character(row.original))}, ${Codegen.literal(character(row.italic))}],`).join('\n')}\n]);`, 'export { ItalicMappings };']);
});

const macEncodings = Effect.fnUntraced(function* ({ data }: { readonly data: string }) {
    const mappings = join(data, 'apple-mappings');
    const scripts = yield* FileSystem.FileSystem.use((fs) => fs.readDirectory(mappings)).pipe(Effect.map(Array.sort(Order.String)), Effect.flatMap(Effect.forEach((file) => Effect.map(read(mappings, file), (mapping) => ({ name: parse(file).name, mapping })), { concurrency: 'unbounded' })));
    return render([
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
    ]);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default Record.map({ hyphenation, 'composition/operator-dictionary.ts': operatorDictionary, 'font/mac-encodings.ts': macEncodings, 'text/italic-mappings.ts': italicMappings }, (make) => ({ sources: { data: { package: 'typography-data', inputs: ['flake'], system: 'x86_64-linux' } }, make }));
