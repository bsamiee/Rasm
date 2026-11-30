import { Report, Row } from '@rasm/agent-report';
import { Handle, Handles } from '@rasm/mcp/server';
import { Unmatched } from '@rasm/search/unmatched';
import { Kerning } from '@rasm/typography/composition/kerning';
import { Line } from '@rasm/typography/composition/line';
import { CharacterSets } from '@rasm/typography/font/character-sets';
import { Face } from '@rasm/typography/font/face';
import type { FontSource } from '@rasm/typography/font/source';
import { drawsKashida, TATWEEL } from '@rasm/typography/script-families/perso-arabic/kashida';
import { Quran } from '@rasm/typography/script-families/perso-arabic/quran';
import { expandToWords, Span } from '@rasm/typography/shaping/segmentation';
import { ShapedText } from '@rasm/typography/shaping/shaped-text';
import { TextStyle } from '@rasm/typography/style/text';
import { Array, Cause, Context, Effect, FileSystem, Layer, MutableHashMap, Number, Option, Record, Schema, SchemaGetter, type Scope, Stream, Struct } from 'effect';
import { Tool, Toolkit } from 'effect/ai';

// --- [TYPES] ---------------------------------------------------------------------------

interface Typesetter {
    readonly runs: (
        target: string,
    ) => Effect.Effect<{ readonly specifier: string; readonly start: number; readonly length: number; readonly runs: readonly { readonly text: string; readonly font: string; readonly axes: (typeof Face.Instance.Type)['coordinates']; readonly pointSize: number; readonly settings: TextStyle }[] }, Error>;
    readonly font: (name: string) => Effect.Effect<Schema.JsonObject, Error>;
    readonly source: (name: string, characters: string) => Effect.Effect<Option.Option<FontSource>, Error>;
    readonly kern: (request: { readonly target: string; readonly restore: Option.Option<Pick<(typeof ShapedText.Run.Type)['kerns'][number], 'index' | 'length'>>; readonly kerns: (typeof ShapedText.Run.Type)['kerns'] }) => Effect.Effect<{ readonly specifier: string; readonly written: number }, Error>;
    readonly typeset: (request: typeof Typesetting.Type) => Effect.Effect<TextStyle, Error>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODES = { kern: { restores: false, shapes: true }, replace: { restores: true, shapes: true }, restore: { restores: true, shapes: false } } as const;
const SHAPING = ['item', 'features', 'language', 'script', 'direction', 'vertical', 'clusterLevel', 'flags'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const FONT = Schema.String.annotate({ description: 'Application font, PostScript, or full name, family name selects its Regular or first face' });
const TARGET = Schema.String.annotate({ description: 'Text or text container specifier' });
const Typesetting = Schema.Struct({ target: TARGET.annotate({ description: 'Text or text container specifier, / for text defaults' }), settings: Schema.OptionFromOptionalKey(TextStyle.Partial.check(Schema.isMinProperties(1))) });
const Specimen = Schema.Struct({ face: Face, shaped: Schema.OptionFromOptionalKey(Schema.Union([ShapedText, Line])), choices: Schema.Array(Face.fields.layout.Choice) });
const Font = Schema.Struct({ facts: Schema.JsonObject, specimen: Schema.OptionFromOptionalKey(Specimen) });
const Tools = Toolkit.make(
    Tool.make('font', {
        description: 'Returns application font with its face, and shapes text in it at em positions, set as a line to width when given, its runs cut at bidi levels and placed in visual order',
        parameters: Face.Instance.pipe(
            Schema.fieldsAssign({
                text: Schema.OptionFromOptionalKey(ShapedText.Run.fields.text.annotate({ description: 'Text to shape and check glyphs, levels setting each direction in a line, no geometry when absent' })),
                ...Struct.pick(ShapedText.Run.fields, SHAPING),
                name: FONT,
                width: Schema.OptionFromOptionalKey(Schema.Finite.annotate({ description: 'Line width in em to justify text to, natural width when absent' })),
                settings: TextStyle.Partial.pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
            }),
        ),
        success: Font.pipe(Schema.encodeTo(Schema.JsonObject, { decode: SchemaGetter.forbidden(() => 'font JSON decodes to no facts and specimen'), encode: SchemaGetter.transform(({ facts, ...specimen }: typeof Font.Encoded) => ({ ...facts, ...specimen })) })),
        failure: Schema.ErrorInstance(),
        dependencies: [Handle],
    }).annotate(Tool.Readonly, true),
    Tool.make('kerning', {
        description:
            "Fits kerning and baseline shift between letters from glyph outlines across text, story or frame widened to whole words: Latin pairs the face leaves unkerned tighten where their outlines leave more room than the face's own spacing of each side, calibrated from its standards, stated pairs, and unkerned pairs, never loosening, and pairs the face kerns keep its value; Perso-Arabic joins nest by joining-group rows; a pair across bidi levels kerns the visual neighbours facing the gap its insertion point opens, and stays unkerned where that point opens none between them; writes manual kerning where it departs from metrics kerning, in one undo step, reporting each face's calibration",
        parameters: Schema.Struct({
            target: TARGET,
            rules: Kerning.pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(Kerning.make({})))),
            mode: Schema.OptionFromOptionalKey(Schema.Literals(Record.keys(MODES)).annotate({ description: 'kern keeps manual kerning. replace restores metrics kerning across the words, then kerns. restore writes metrics kerning alone. Absent, a whole story kerns and text inside one replaces' })),
        }),
        success: Report.schema,
        failure: Schema.ErrorInstance(),
        dependencies: [Handle],
    }),
    Tool.make('typeset', {
        description: 'Reads settings of text, story, frame or text defaults, or writes given settings in one undo step, turning off stylistic sets rival to one turned on and refusing kashida for runs holding Perso-Arabic letters or no letter in a face with no tatweel advance and no jalt',
        parameters: Typesetting,
        success: TextStyle,
        failure: Schema.ErrorInstance(),
        dependencies: [Handle],
    }),
    Tool.make('quran', {
        description: 'Returns the text of the ayahs of a surah or division from CSV files or a mushaf, its basmalah a line before ayah 1, each ayah closed by a number mark the named application font draws and each line by separator',
        parameters: Schema.Struct({ source: Quran.Source, selection: Quran.Selection, face: FONT, numberingSystem: TextStyle.fields.numberingSystem, separator: Schema.String.annotate({ description: 'Text after each line' }) }),
        success: Report.schema,
        failure: Schema.ErrorInstance(),
        dependencies: [Handle],
    }).annotateMerge(Context.make(Tool.Readonly, true).pipe(Context.add(Tool.OpenWorld, false))),
    Tool.make('symbols', {
        description: 'Lists the symbols of a TSV file that the named application font draws, one line per set',
        parameters: Schema.Struct({ file: Schema.String.check(Schema.isStartingWith('/')).annotate({ description: 'Symbol TSV path, one column of hexadecimal code points per set' }), face: FONT }),
        success: Report.schema,
        failure: Schema.ErrorInstance(),
        dependencies: [Handle],
    }).annotateMerge(Context.make(Tool.Readonly, true).pipe(Context.add(Tool.OpenWorld, false))),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const specimen = Effect.fnUntraced(function* (data: FontSource, given: Tool.Parameters<typeof Tools.tools.font>) {
    const face = yield* Face.open(data, Struct.pick(given, Struct.keys(Face.Instance.fields)));
    const run = Option.map(given.text, (text) => ShapedText.Run.make({ ...Struct.pick(given, SHAPING), text }));
    const settings = yield* TextStyle.merge(TextStyle.make({}), Struct.evolve(given.settings, { features: (features = {}) => face.layout.exclusive(features) }));
    const natural = Option.map(run, (shaping) => ShapedText.of(face, shaping, settings));
    const justified = Option.map(Option.all([run, given.width]), ([shaping, width]) => Line.of([{ face, run: shaping, settings }], width));
    return { face, shaped: Option.orElse(justified, () => natural), choices: Option.match(natural, { onNone: () => [], onSome: (shaped) => face.layout.choices(shaped) }) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const TypographyTools = {
    layer: ({ available, typesetter }: { readonly available: Effect.Effect<boolean, Error>; readonly typesetter: Effect.Effect<Typesetter, Error, Handle | Scope.Scope> }) =>
        Layer.provide(
            Handles.toolkit(Tools, { annotations: Context.make(Handles.Visibility, available) }),
            Tools.toLayer(
                Effect.gen(function* () {
                    const files = yield* FileSystem.FileSystem;
                    const openFace = Effect.fnUntraced(function* (host: Typesetter, name: string, characters: string, instance?: typeof Face.Instance.Type) {
                        const source = yield* host.source(name, characters);
                        return yield* Face.open(yield* Effect.fromOption(source, () => Unmatched.of({ subject: 'installed font', query: Option.some(name) })), instance);
                    });
                    const openFaces = (host: Typesetter, runs: Effect.Success<ReturnType<Typesetter['runs']>>['runs'], first: number, last: number, extra: string) => {
                        const styled = Span.styled(runs, first, last);
                        const groups = styled.reduce(
                            (held, run) => MutableHashMap.modifyAt(held, Struct.pick(run, ['font', 'axes']), (group) => Option.some(Option.match(group, { onNone: () => [run], onSome: Array.append(run) }))),
                            MutableHashMap.empty<Pick<(typeof styled)[number], 'font' | 'axes'>, readonly (typeof styled)[number][]>(),
                        );
                        return Effect.forEach(groups, ([{ font, axes }, group]) => Effect.map(openFace(host, font, [...group.map(Struct.get('text')), extra].join(''), Face.Instance.make({ coordinates: axes })), (face) => ({ font, face, group })));
                    };
                    return {
                        font: Effect.fnUntraced(function* (given) {
                            const host = yield* typesetter;
                            const [facts, source] = yield* Effect.all([
                                host.font(given.name),
                                host.source(
                                    given.name,
                                    Option.getOrElse(given.text, () => ''),
                                ),
                            ]);
                            return { facts, specimen: yield* Effect.transposeOption(Option.map(source, (data) => specimen(data, given))) };
                        }, Effect.scoped),
                        kerning: Effect.fnUntraced(function* ({ target, rules, mode }) {
                            const host = yield* typesetter;
                            const selection = yield* host.runs(target);
                            const text = selection.runs.map(Struct.get('text')).join('');
                            const [first, last] = expandToWords(text, selection.start, selection.start + selection.length);
                            const { restores, shapes } = MODES[Option.getOrElse(mode, () => (selection.length === text.length ? 'kern' : 'replace'))];
                            const restore = Option.liftPredicate({ index: first, length: last - first }, ({ length }) => restores && length > 0);
                            const faces = shapes && first < last ? yield* openFaces(host, selection.runs, first, last, '') : [];
                            const runs = Array.sortWith(
                                faces.flatMap(({ face, group }) => Array.cartesian([face], group)).map(([face, { start, end, settings, pointSize }]) => ({ span: Span.make({ start, end }), face, settings, size: pointSize })),
                                ({ span }) => span.start,
                                Number.Order,
                            );
                            const groups = yield* Array.match(runs, {
                                onEmpty: () => Effect.succeed([]),
                                onNonEmpty: (styled) =>
                                    rules.kerns(text, styled).pipe(
                                        Handles.progress((_, at) => ({ progress: at + 1, total: styled.length })),
                                        Stream.runCollect,
                                    ),
                            });
                            const kerns = groups.flatMap(Struct.get('rows'));
                            const calibrated = Map.groupBy(groups.flatMap(Struct.get('calibrated')), Struct.get('face'));
                            const { specifier, written } = yield* host.kern({ target: selection.specifier, restore, kerns });
                            return new Report({
                                rows: [
                                    new Row({ head: [specifier] }),
                                    ...faces
                                        .flatMap(({ face, font }) => Array.cartesian([font], calibrated.get(face) ?? []))
                                        .map(([font, { scriptFamily, pairs, residual }]) => new Row({ head: [font], facts: [scriptFamily, pairs === 0 ? 'prior' : Report.format.count(pairs, { one: 'stated pair', other: 'stated pairs' }), `residual ${Report.format.count(residual)} em`] })),
                                    new Row({ head: ['across levels'], value: Report.format.count(Number.sumAll(groups.map(Struct.get('across'))), { one: 'pair unkerned, no point opening its gap', other: 'pairs unkerned, no point opening their gaps' }) }),
                                    ...Option.toArray(restore).map(({ length }) => new Row({ head: ['restored'], value: `metrics kerning across ${Report.format.count(length, { one: 'character', other: 'characters' })}` })),
                                    new Row({ head: ['written'], value: `${Report.format.count(written)} of ${Report.format.count(kerns.length, { one: 'kerning row', other: 'kerning rows' })}` }),
                                ],
                            });
                        }, Effect.scoped),
                        typeset: Effect.fnUntraced(function* ({ target, settings }) {
                            const host = yield* typesetter;
                            const elongating = Option.exists(Option.flatMapNullishOr(settings, Struct.get('kashida')), TextStyle.fields.kashida.schema.elongated);
                            const featured = Option.isSome(Option.flatMapNullishOr(settings, Struct.get('features')));
                            const faces = elongating || featured ? yield* Effect.flatMap(host.runs(target), ({ runs, start, length }) => openFaces(host, runs, start, start + length, elongating ? String.fromCodePoint(TATWEEL) : '')) : [];
                            const broken = elongating ? faces.filter(({ face, group }) => !drawsKashida(face, group.map(Struct.get('text')).join(''))) : [];
                            yield* Array.match(broken, {
                                onEmpty: () => Effect.void,
                                onNonEmpty: (fonts) => new Cause.IllegalArgumentError(`Kashida breaks the joins of ${Report.format.list(fonts.map(Struct.get('font')), 'conjunction')}, as they draw no tatweel with a positive advance and hold no jalt, so set kashida to None or apply a face that has either`),
                            });
                            return yield* host.typeset({ target, settings: Option.map(settings, Struct.evolve({ features: (features = {}) => faces.reduce((exclusive, { face }) => face.layout.exclusive(exclusive), features) })) });
                        }, Effect.scoped),
                        quran: Effect.fnUntraced(function* ({ source, selection, face: name, numberingSystem, separator }) {
                            const [host, quran] = yield* Effect.all([typesetter, Quran.read(source).pipe(Effect.provideService(FileSystem.FileSystem, files))]);
                            const text = yield* Quran.text(quran, separator, (marks) => openFace(host, name, marks), TextStyle.make({ numberingSystem }))(selection);
                            return new Report({ rows: Report.of(text).rows, budget: globalThis.Number.POSITIVE_INFINITY });
                        }, Effect.scoped),
                        symbols: Effect.fnUntraced(function* ({ file, face: name }) {
                            const [host, symbols] = yield* Effect.all([typesetter, Effect.flatMap(files.readFileString(file), CharacterSets.decode)]);
                            const face = yield* openFace(host, name, Record.values(symbols.sets).flat().join(''));
                            return new Report({ rows: Record.collect(symbols.supported(face).sets, (set, characters) => new Row({ head: [set], value: Array.match(characters, { onEmpty: () => 'none drawn', onNonEmpty: Array.join(' ') }) })) });
                        }, Effect.scoped),
                    };
                }),
            ),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TypographyTools };
