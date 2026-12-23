import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Array, Cause, Codegen, Effect, FileSystem, Function, Number, Option, Order, Path, Predicate, Record, Result, Schema, Stdio, Stream, Struct } from 'effect';
import { Xml, Yaml } from 'effect/encoding';
import type { PatternData } from 'justif/hyphenate/liang';

// --- [VALUES] --------------------------------------------------------------------------

const SOURCE = { folders: { patterns: 'hyph-utf8/tex/generic/hyph-utf8/patterns/txt', headers: 'hyph-utf8/tex/generic/hyph-utf8/patterns/tex', mappings: 'collaboration/source/conversion-to-xml/org/tug/texhyphen' }, headerEnds: [String.raw`\patterns`, '='.repeat(42)] } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const PatternFile = Schema.TemplateLiteralParser(['hyph-', Schema.String, '.pat.txt']);
const Minimums = Schema.Struct({ left: Schema.Natural, right: Schema.Natural });
const Header = Schema.Struct({ hyphenmins: Schema.Struct({ typesetting: Schema.optionalKey(Minimums), generation: Schema.optionalKey(Minimums) }) });
const CodeMapping = Schema.Struct({ code: Schema.String, 'fop-code': Schema.String });
const PatternJson = Schema.fromJsonString(Schema.Struct({ packed: Schema.String, exceptions: Schema.optionalKey(Schema.String), leftmin: Schema.Natural, rightmin: Schema.Natural, locale: Schema.optionalKey(Schema.String) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const words = (text: string) => text.split(/\s+/v).filter((word) => word.length > 0);

const canonical = (tag: string) => Effect.try({ try: () => new Intl.Locale(tag).toString(), catch: (cause) => new Cause.UnknownError(cause, `${tag} is not a BCP 47 language tag`) });

const decodeArguments = Schema.decodeUnknownEffect(Schema.Tuple([Schema.NonEmptyString, Schema.NonEmptyString]));
const decodePatternFile = Schema.decodeUnknownResult(PatternFile);
const decodeHeader = Schema.decodeUnknownEffect(Header);
const decodeCodeMapping = Schema.decodeUnknownEffect(CodeMapping);
const encodePattern = Schema.encodeEffect(PatternJson);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const main = Effect.gen(function* () {
    const [fs, path, [folder, product]] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Stdio.Stdio.use(({ args }) => Effect.flatMap(args, decodeArguments))]);
    const at = (kind: keyof typeof SOURCE.folders, ...name: readonly string[]) => path.join(product, 'tex-hyphen', SOURCE.folders[kind], ...name);
    const tags = Array.filterMap(yield* fs.readDirectory(at('patterns')), (name) => decodePatternFile(name)).map(([, tag]) => tag);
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
                                    Array.takeWhile(tex.split('\n'), (line) => !SOURCE.headerEnds.some((end) => line.includes(end)))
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
                const shared = Number.sumAll(Array.takeWhile(Array.zip(Array.fromIterable(previous), Array.fromIterable(pattern)), ([held, next]) => held === next).map(([held]) => held.length));
                return [pattern, `${String.fromCharCode(48 + shared)}${pattern.slice(shared)}`];
            });
            return { tag, key, data: { packed: packed.join(' '), ...Option.match(exceptions, { onNone: () => ({}), onSome: (text) => ({ exceptions: words(text).join(' ') }) }), leftmin: left, rightmin: right, ...(cased && { locale: key }) } satisfies PatternData };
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
    const hyphenation = path.join(folder, 'hyphenation');
    const tables = path.join(hyphenation, 'tables');
    yield* fs.makeDirectory(tables, { recursive: true });
    yield* Effect.forEach(chosen, ({ key, data }) => Effect.flatMap(encodePattern(data), (json) => fs.writeFileString(path.join(tables, `${key}.json`), json)), { concurrency: 'unbounded', discard: true });
    yield* fs.writeFileString(
        path.join(hyphenation, 'languages.ts'),
        new Codegen.Module()
            .add(
                Codegen.join(
                    [
                        Codegen.code`const languages = {\n${Codegen.join(
                            Array.sortWith([...chosen.map(({ key }) => ({ key, target: key })), ...aliases], Struct.get('key'), Order.String).map(({ key, target }) => Codegen.code`    ${Codegen.propertyKey(key)}: () => import(${Codegen.literal(`#/hyphenation/tables/${target}.json`)}, { with: { type: 'json' } }),`),
                            '\n',
                        )}\n} as const;`,
                        'export { languages };',
                    ],
                    '\n\n',
                ),
            )
            .print(),
    );
    yield* Effect.annotateLogs(Effect.logInfo('wrote tex-hyphen pattern tables'), {
        languages: chosen.length,
        aliases: Record.fromIterableWith(aliases, ({ key, target }) => [key, target]),
        dropped: Array.difference(tags, chosen.map(Struct.get('tag'))),
        locales: chosen.flatMap(({ data }) => (Predicate.hasProperty(data, 'locale') ? [data.locale] : [])),
    });
});

runMain(main.pipe(Effect.provide(layer)));
