import { join, parse } from 'node:path';
import { Array, Cause, Codegen, Effect, FileSystem, Function, Option, Order, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Xml, Yaml } from 'effect/encoding';
import type { PatternData } from 'justif/hyphenate/liang';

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

const read = (...path: readonly [folder: string, ...names: readonly string[]]) => FileSystem.FileSystem.use((fs) => fs.readFileString(join(...path)));

const render = (fragments: readonly Codegen.Fragment[]) => new Codegen.Module().add(Codegen.join(fragments, '\n\n')).print();

// --- [HYPHENATION]

const canonical = (tag: string) => Effect.try({ try: () => new Intl.Locale(tag).toString(), catch: (cause) => new Cause.UnknownError(cause, `${tag} is not a BCP 47 language tag`) });

const words = (text: string) => text.split(/\s+/v).filter((word) => word.length > 0);

const decodePatternFile = Schema.decodeUnknownResult(PatternFile);
const decodeHeader = Schema.decodeUnknownEffect(Header);
const decodeCodeMapping = Schema.decodeUnknownEffect(CodeMapping);
const encodePattern = Schema.encodeEffect(PatternJson);

const hyphenation = Effect.fnUntraced(function* (data: string) {
    const fs = yield* FileSystem.FileSystem;
    const pathOf = (kind: keyof typeof HYPHENATION.folders, ...name: readonly string[]) => join(data, 'tex-hyphen', HYPHENATION.folders[kind], ...name);
    const tags = Array.sort(
        Array.filterMap(yield* fs.readDirectory(pathOf('patterns')), (name) => decodePatternFile(name)).map(([, tag]) => tag),
        Order.String,
    );
    const sources = yield* Effect.forEach(
        tags,
        Effect.fnUntraced(function* (tag) {
            const [key, patterns, exceptions, { left, right }] = yield* Effect.all(
                [
                    canonical(tag),
                    fs.readFileString(pathOf('patterns', `hyph-${tag}.pat.txt`)),
                    Effect.when(fs.readFileString(pathOf('patterns', `hyph-${tag}.hyp.txt`)), fs.exists(pathOf('patterns', `hyph-${tag}.hyp.txt`))),
                    fs.readFileString(pathOf('headers', `hyph-${tag}.tex`)).pipe(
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
            const hasSpecialCasing = new Set(`${patterns}${Option.getOrElse(exceptions, () => '')}`).values().some((character) => {
                const upper = character.toLocaleUpperCase(key);
                return upper.toLocaleLowerCase(key) !== upper.toLowerCase();
            });
            const [, packed] = Array.mapAccum(Array.sort(words(patterns), Order.String), '', (previous, pattern) => {
                const shared = Math.sumPrecise(Array.takeWhile(Array.zip(Array.fromIterable(previous), Array.fromIterable(pattern)), ([character, next]) => character === next).map(([character]) => character.length));
                return [pattern, `${String.fromCharCode(48 + shared)}${pattern.slice(shared)}`];
            });
            return { tag, key, hyphens: { packed: packed.join(' '), ...Option.match(exceptions, { onNone: () => ({}), onSome: (text) => ({ exceptions: words(text).join(' ') }) }), leftmin: left, rightmin: right, ...(hasSpecialCasing && { locale: key }) } satisfies PatternData };
        }),
        { concurrency: 'unbounded' },
    );
    const primarySources = yield* Effect.forEach(Record.toEntries(Array.groupBy(sources, Struct.get('key'))), ([key, group]) =>
        Effect.fromOption(Array.findFirst(group, ({ tag }) => group.length === 1 || tag.toLowerCase() === key.toLowerCase())).pipe(Effect.mapError(() => new Cause.UnknownError(group, `${group.map(Struct.get('tag')).join(', ')} canonicalize to ${key} and none is spelled ${key}`))),
    );
    const keys = new Map(primarySources.map(({ tag, key }) => [tag, key]));
    const languageKeys = new Set(keys.values());
    const codeAliases = yield* fs.readFileString(pathOf('mappings', 'codemapping.xml')).pipe(
        Effect.flatMap((xml) => Effect.fromResult(Xml.parse(xml))),
        Effect.flatMap((root) => Effect.forEach(Xml.children(root, 'code-mapping'), ({ attributes }) => decodeCodeMapping(attributes))),
        Effect.flatMap(
            Effect.filterMapEffect(
                Effect.fnUntraced(function* ({ code, 'fop-code': fop }) {
                    const alias = yield* fop.length === 0 ? Effect.succeedNone : Effect.asSome(canonical(fop.replaceAll('_', '-')));
                    return Option.all({ key: alias, target: Option.fromUndefinedOr(keys.get(code)) }).pipe(
                        Option.filter(({ key }) => !languageKeys.has(key)),
                        Result.fromOption(Function.constVoid),
                    );
                }),
            ),
        ),
    );
    const aliases = yield* Effect.forEach(Record.toEntries(Array.groupBy(codeAliases, Struct.get('key'))), ([key, group]) => {
        const targets = Array.dedupe(group.map(Struct.get('target')));
        return Predicate.isTupleOf(targets, 1) ? Effect.succeed({ key, target: targets[0] }) : Effect.fail(new Cause.UnknownError(group, `${key} names ${targets.join(' and ')}`));
    });
    const tablePath = (key: string) => `tables/${key}.json`;
    const tables = yield* Effect.all(Record.fromIterableWith(primarySources, ({ key, hyphens }) => [tablePath(key), encodePattern(hyphens)]));
    const languages = render([
        Codegen.code`const languages = {\n${Codegen.join(
            Array.sortWith([...primarySources.map(({ key }) => ({ key, target: key })), ...aliases], Struct.get('key'), Order.String).map(({ key, target }) => Codegen.code`    ${Codegen.propertyKey(key)}: () => import(${Codegen.literal(`#/generated/${tablePath(target)}`)}, { with: { type: 'json' } }),`),
            '\n',
        )}\n} as const;`,
        'export { languages };',
    ]);
    yield* Effect.annotateLogs(Effect.logInfo('wrote tex-hyphen pattern tables'), {
        languages: primarySources.length,
        aliases: Record.fromIterableWith(aliases, ({ key, target }) => [key, target]),
        dropped: Array.difference(tags, primarySources.map(Struct.get('tag'))),
        locales: primarySources.flatMap(({ hyphens }) => (Predicate.hasProperty(hyphens, 'locale') ? [hyphens.locale] : [])),
    });
    return { ...tables, 'languages.ts': languages };
});

// --- [UNICODE]

const codePoints = (text: string) =>
    text
        .matchAll(/(?<=U\+)[\dA-F]+/gv)
        .map(([hex]) => Number.parseInt(hex, 16))
        .toArray();

const character = (text: string) => String.fromCodePoint(...codePoints(text));

const entry = ({ lspace: [lspace], rspace: [rspace], properties }: typeof Row.Type) => ({ lspace, rspace, ...Record.fromIterableWith(OPERATOR_PROPERTIES, (property) => [property, properties.split(' ').includes(property)] as const) });

const table = <Fields extends Schema.Struct.Fields>(data: string, file: string, row: Schema.Struct<Fields>) =>
    read(data, 'mathml-core', 'tables', file).pipe(
        Effect.flatMap((html) =>
            Effect.fromOption(
                Array.findFirst(html.matchAll(/<table.+?<\/table>/gsv), ([markup]) =>
                    Xml.parse(markup.replaceAll(/[&<](?![#\/a-z])/gv, (mark) => `&#${mark.charCodeAt(0)};`)).pipe(
                        Result.getSuccess,
                        Option.map((root) => Xml.children(root, 'tr').map((tr) => Xml.children(tr, '*').map(Xml.text))),
                        Option.filter(Array.isArrayNonEmpty),
                        Option.map(([names, ...rows]) => ({ names: names.map((name) => name.toLowerCase()), rows })),
                        Option.filter(({ names }) => Struct.keys(row.fields).every((field) => names.includes(field))),
                    ),
                ),
            ),
        ),
        Effect.flatMap(({ names, rows }) => Effect.forEach(rows, (cells) => Schema.decodeUnknownEffect(row)(Record.fromEntries(Array.zip(names, cells))))),
    );

const operatorDictionary = Effect.fnUntraced(function* (data: string) {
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
                (content, rows) =>
                    Codegen.code`        ${Codegen.propertyKey(content)}: { ${Codegen.join(
                        rows.map((row) => Codegen.code`${row.form}: ${record(entry(row))}`),
                        ', ',
                    )} },`,
            ),
            '\n',
        )}\n    },\n    fallback: ${record(fallback)},\n    inline: new Set([${codePoints(inline).join(', ')}]),\n};`,
        'export { OperatorDictionary };',
    ]);
});

const italicMappings = Effect.fnUntraced(function* (data: string) {
    const italic = yield* table(data, 'mathvariants-italic.html', Mapping);
    return render([`const ItalicMappings: ReadonlyMap<string, string> = new Map([\n${italic.map((row) => `    [${Codegen.literal(character(row.original))}, ${Codegen.literal(character(row.italic))}],`).join('\n')}\n]);`, 'export { ItalicMappings };']);
});

const macEncodings = Effect.fnUntraced(function* (data: string) {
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const generate = ({ data }: { readonly data: string }) =>
    Effect.all({ patterns: hyphenation(data), 'operator-dictionary.ts': operatorDictionary(data), 'mac-encodings.ts': macEncodings(data), 'italic-mappings.ts': italicMappings(data) }, { concurrency: 'unbounded' }).pipe(Effect.map(({ patterns, ...unicode }) => ({ ...patterns, ...unicode })));

// --- [EXPORTS] -------------------------------------------------------------------------

export default { generated: { sources: { data: { package: 'typesetting-data', inputs: ['flake'], system: 'x86_64-linux' } }, make: generate } };
