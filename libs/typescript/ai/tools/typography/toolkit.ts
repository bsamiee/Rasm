import { Report } from '@rasm/agent-report';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Unmatched } from '@rasm/search/unmatched';
import { Kerning } from '@rasm/typography/composition/kerning';
import { Line } from '@rasm/typography/composition/line';
import { CharacterSets } from '@rasm/typography/font/character-sets';
import { Face } from '@rasm/typography/font/face';
import type { FontSource } from '@rasm/typography/font/source';
import { KashidaJustification } from '@rasm/typography/script-families/perso-arabic/kashida';
import { Quran } from '@rasm/typography/script-families/perso-arabic/quran';
import { ShapedText } from '@rasm/typography/shaping/shaped-text';
import { Span } from '@rasm/typography/shaping/span';
import { TextStyle } from '@rasm/typography/style/text';
import { Array, Cause, Context, Effect, FileSystem, Layer, MutableHashMap, Number, Option, Record, Schema, SchemaGetter, type Scope, Stream, Struct } from 'effect';
import { Tool, Toolkit } from 'effect/ai';
import { Digest } from 'effect/crypto';

// --- [TYPES] ---------------------------------------------------------------------------

interface Typesetter {
    readonly runs: (
        target: string,
    ) => Effect.Effect<{ readonly specifier: string; readonly start: number; readonly length: number; readonly runs: readonly { readonly text: string; readonly font: string; readonly axes: (typeof Face.Instance.Type)['coordinates']; readonly pointSize: number; readonly settings: TextStyle }[] }, Error>;
    readonly font: (name: string) => Effect.Effect<Schema.JsonObject, Error>;
    readonly source: (name: string, characters: string) => Effect.Effect<Option.Option<FontSource>, Error>;
    readonly kern: (request: { readonly target: string; readonly restore: Option.Option<Pick<(typeof ShapedText.Run.Type)['kerns'][number], 'index' | 'length'>>; readonly kerns: (typeof ShapedText.Run.Type)['kerns'] }) => Effect.Effect<{ readonly specifier: string; readonly written: number }, Error>;
    readonly typeset: (request: { readonly target: string; readonly settings: Option.Option<typeof TextStyle.Partial.Type> }) => Effect.Effect<TextStyle, Error>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODES = { kern: { restores: false, shapes: true }, replace: { restores: true, shapes: true }, restore: { restores: true, shapes: false } } as const;

// --- [MODELS] --------------------------------------------------------------------------

const SHAPING = Struct.omit(ShapedText.Run.fields, ['text', 'kerns']);
const FONT = Schema.String.annotate({ description: 'Font, PostScript, or full name, or family name for its Regular or first face' });
const TARGET = Schema.String.annotate({ description: 'Text or text container specifier' });
const Specimen = Schema.Struct({ face: Face, shaped: Schema.OptionFromOptionalKey(Schema.Union([ShapedText, Line])), choices: Schema.Array(Face.fields.layout.Choice) });
const Font = Schema.Struct({ facts: Schema.JsonObject, specimen: Schema.OptionFromOptionalKey(Specimen) });
const Tools = Toolkit.make(
    Tool.make('font', {
        description: 'Returns facts and face of an application font, and text shaped in it at em positions, one line with logical runs and bidi levels when given a width',
        parameters: Face.Instance.pipe(
            Schema.fieldsAssign({
                text: Schema.OptionFromOptionalKey(ShapedText.Run.fields.text.annotate({ description: 'Text shaped, face alone when absent' })),
                ...SHAPING,
                name: FONT,
                width: Schema.OptionFromOptionalKey(Schema.Finite.annotate({ description: 'Line width in em to justify text to' })),
                settings: TextStyle.Partial.pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
            }),
        ),
        success: Font.pipe(Schema.encodeTo(Schema.JsonObject, { decode: SchemaGetter.forbidden(() => 'font JSON decodes to no facts and specimen'), encode: SchemaGetter.transform(({ facts, ...specimen }: typeof Font.Encoded) => ({ ...facts, ...specimen })) })),
        failure: Schema.ErrorInstance(),
        dependencies: [Server.Handle],
    }).annotate(Tool.Readonly, true),
    Tool.make('kerning', {
        description: 'Fits manual kerning and baseline shift from glyph outlines across text widened to whole words, in one undo step: tightens Latin pairs the face leaves unkerned, and nests Perso-Arabic joins',
        parameters: Schema.Struct({
            target: TARGET,
            rules: Kerning.pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(Kerning.make({})))),
            mode: Schema.OptionFromOptionalKey(Schema.Literals(Record.keys(MODES)).annotate({ description: 'kern keeps manual kerning, replace first restores metrics kerning, restore does that alone; absent, whole stories kern and text inside one replaces' })),
        }),
        success: Report.schema,
        failure: Schema.ErrorInstance(),
        dependencies: [Server.Handle],
    }),
    Tool.make('typeset', {
        description: 'Reads text settings, or writes given ones in one undo step, turning off stylistic sets rival to one turned on and refusing kashida a face cannot draw',
        parameters: Schema.Struct({
            target: TARGET.annotate({ description: 'Text or text container specifier, / for text defaults' }),
            settings: Schema.OptionFromOptionalKey(TextStyle.Partial.check(Schema.isMinProperties(1))),
        }),
        success: TextStyle,
        failure: Schema.ErrorInstance(),
        dependencies: [Server.Handle],
    }),
    Tool.make('quran', {
        description: 'Returns ayahs of a surah or division from CSV files or a mushaf, basmalah on a line before ayah 1, each closed by a number mark the face draws',
        parameters: Schema.Struct({ source: Quran.Source, selection: Quran.Selection, face: FONT, numberingSystem: TextStyle.fields.numberingSystem, separator: Schema.String.annotate({ description: 'Text after each line' }) }),
        success: Report.schema,
        failure: Schema.ErrorInstance(),
        dependencies: [Server.Handle],
    }).annotateMerge(Context.make(Tool.Readonly, true).pipe(Context.add(Tool.OpenWorld, false))),
    Tool.make('symbols', {
        description: 'Lists symbols of a TSV file the face draws, one line per set',
        parameters: Schema.Struct({ file: Schema.String.check(Schema.isStartingWith('/')).annotate({ description: 'TSV with one column of hexadecimal code points per set' }), face: FONT }),
        success: Report.schema,
        failure: Schema.ErrorInstance(),
        dependencies: [Server.Handle],
    }).annotateMerge(Context.make(Tool.Readonly, true).pipe(Context.add(Tool.OpenWorld, false))),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const specimen = Effect.fnUntraced(function* (data: FontSource, given: Tool.Parameters<typeof Tools.tools.font>) {
    const face = yield* Face.open(data, Struct.pick(given, Struct.keys(Face.Instance.fields)));
    const run = Option.map(given.text, (text) => ShapedText.Run.make({ ...Struct.pick(given, Struct.keys(SHAPING)), text }));
    const settings = yield* TextStyle.merge(TextStyle.make({}), Struct.evolve(given.settings, { features: (features = {}) => face.layout.exclusive(features) }));
    const natural = Option.map(run, (shaping) => ShapedText.of(face, shaping, settings));
    const justified = Option.map(Option.all([run, given.width]), ([shaping, width]) => Line.of([{ face, run: shaping, settings }], width));
    return { face, shaped: Option.orElse(justified, () => natural), choices: Option.match(natural, { onNone: () => [], onSome: (shaped) => face.layout.choices(shaped) }) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const TypographyTools = {
    layer: ({ available, typesetter }: { readonly available: Effect.Effect<boolean, Error>; readonly typesetter: Effect.Effect<Typesetter, Error, Context.Service.Identifier<typeof Server.Handle> | Scope.Scope> }) =>
        Layer.provide(
            Server.toolkit(Tools, { annotations: Context.make(Server.Visibility, available) }),
            Tools.toLayer(
                Effect.gen(function* () {
                    const [files, digest] = yield* Effect.all([FileSystem.FileSystem, Digest.Digest]);
                    const openFace = Effect.fnUntraced(
                        function* (host: Typesetter, name: string, characters: string, instance?: typeof Face.Instance.Type) {
                            const source = yield* host.source(name, characters);
                            return yield* Face.open(yield* Effect.fromOption(source, () => Unmatched.of({ subject: 'installed font', query: Option.some(name) })), instance);
                        },
                        Effect.provideService(Digest.Digest, digest),
                    );
                    const openFaces = (host: Typesetter, runs: Effect.Success<ReturnType<Typesetter['runs']>>['runs'], range: Span, extra: string) => {
                        const styled = range.sliceRuns(runs);
                        const groups = styled.reduce(
                            (held, run) => MutableHashMap.modifyAt(held, Struct.pick(run, ['font', 'axes']), (group) => group.pipe(Option.match({ onNone: () => [run], onSome: Array.append(run) }), Option.some)),
                            MutableHashMap.empty<Pick<(typeof styled)[number], 'font' | 'axes'>, readonly (typeof styled)[number][]>(),
                        );
                        return Effect.forEach(groups, ([{ font, axes }, group]) => Effect.map(openFace(host, font, [...group.map(Struct.get('text')), extra].join(''), Face.Instance.make({ coordinates: axes })), (face) => ({ font, face, group })));
                    };
                    return {
                        font: Effect.fnUntraced(
                            function* (given) {
                                const host = yield* typesetter;
                                const [facts, source] = yield* Effect.all([
                                    host.font(given.name),
                                    host.source(
                                        given.name,
                                        Option.getOrElse(given.text, () => ''),
                                    ),
                                ]);
                                return { facts, specimen: yield* Option.match(source, { onNone: () => Effect.succeedNone, onSome: (data) => Effect.asSome(specimen(data, given)) }) };
                            },
                            Effect.scoped,
                            Effect.provideService(Digest.Digest, digest),
                        ),
                        kerning: Effect.fnUntraced(function* ({ target, rules, mode }) {
                            const host = yield* typesetter;
                            const selection = yield* host.runs(target);
                            const text = selection.runs.map(Struct.get('text')).join('');
                            const range = Span.make({ start: selection.start, end: selection.start + selection.length }).expandToWords(text);
                            const { restores, shapes } = MODES[Option.getOrElse(mode, () => (selection.length === text.length ? 'kern' : 'replace'))];
                            const restore = Option.liftPredicate({ index: range.start, length: range.length }, ({ length }) => restores && length > 0);
                            const faces = shapes && range.length > 0 ? yield* openFaces(host, selection.runs, range, '') : [];
                            const runs = Array.sortWith(
                                faces.flatMap(({ face, group }) => Array.cartesian([face], group)).map(([face, { span, settings, pointSize }]) => ({ span, face, settings, size: pointSize })),
                                ({ span }) => span.start,
                                Number.Order,
                            );
                            const groups = yield* Array.match(runs, {
                                onEmpty: () => Effect.succeed([]),
                                onNonEmpty: (styled) =>
                                    rules.kerns(text, styled).pipe(
                                        ToolCall.progress((_, at) => ({ progress: at + 1, total: styled.length })),
                                        Stream.runCollect,
                                    ),
                            });
                            const kerns = groups.flatMap(Struct.get('rows'));
                            const calibrated = Map.groupBy(groups.flatMap(Struct.get('calibrated')), Struct.get('face'));
                            const { specifier, written } = yield* host.kern({ target: selection.specifier, restore, kerns });
                            return new Report({
                                rows: [
                                    { head: [specifier] },
                                    ...faces
                                        .flatMap(({ face, font }) => Array.cartesian([font], calibrated.get(face) ?? []))
                                        .map(([font, { scriptFamily, pairs, residual }]) => ({ head: [font], facts: [scriptFamily, pairs === 0 ? 'prior' : Report.format.count(pairs, { one: 'stated pair', other: 'stated pairs' }), `residual ${Report.format.number(residual)} em`] })),
                                    { head: ['across levels'], value: Report.format.count(Number.sumAll(groups.map(Struct.get('across'))), { one: 'pair unkerned, no point opening its gap', other: 'pairs unkerned, no point opening their gaps' }) },
                                    ...Option.toArray(restore).map(({ length }) => ({ head: ['restored'], value: `metrics kerning across ${Report.format.count(length, { one: 'character', other: 'characters' })}` })),
                                    { head: ['written'], value: `${Report.format.number(written)} of ${Report.format.count(kerns.length, { one: 'kerning row', other: 'kerning rows' })}` },
                                ],
                            });
                        }, Effect.scoped),
                        typeset: Effect.fnUntraced(function* ({ target, settings }) {
                            const host = yield* typesetter;
                            const elongating = settings.pipe(Option.flatMapNullishOr(Struct.get('kashida')), Option.exists(TextStyle.fields.kashida.schema.elongated));
                            const featured = settings.pipe(Option.flatMapNullishOr(Struct.get('features')), Option.isSome);
                            const faces = elongating || featured ? yield* Effect.flatMap(host.runs(target), ({ runs, start, length }) => openFaces(host, runs, Span.make({ start, end: start + length }), elongating ? KashidaJustification.tatweel : '')) : [];
                            const broken = elongating ? faces.filter(({ face, group }) => !KashidaJustification.isSupported(face, group.map(Struct.get('text')).join(''))) : [];
                            yield* Array.match(broken, {
                                onEmpty: () => Effect.void,
                                onNonEmpty: (fonts) => new Cause.IllegalArgumentError(`kashida: no tatweel advance or jalt in ${Report.format.list(fonts.map(Struct.get('font')), 'disjunction')}, set None or apply a face with either`),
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
                            return new Report({ rows: Record.collect(symbols.supported(face).sets, (set, characters) => ({ head: [set], value: Array.match(characters, { onEmpty: () => 'none drawn', onNonEmpty: Array.join(' ') }) })) });
                        }, Effect.scoped),
                    };
                }),
            ),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TypographyTools };
