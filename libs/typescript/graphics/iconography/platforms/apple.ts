import { Color } from '@rasm/color/color';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Effect, Equivalence, Filter, Match, Option, Predicate, Record, Result, Schema, SchemaGetter, SchemaTransformation, Stream, Struct, UndefinedOr } from 'effect';
import { Xml } from 'effect/encoding';
import { IconographyError } from '#/errors';
import type { Icon } from '#/icon';
import { Ink } from '#/rendition/ink';
import { Renderer } from '#/rendition/renderer';
import { Theme } from '#/rendition/theme';
import { Master } from '#/source/master';
import { MasterFile } from '#/source/master-file';

// --- [TYPES] ---------------------------------------------------------------------------

type Schemed<A> = { readonly light: A; readonly dark: Option.Option<A> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const DOCUMENT = 'icon.json';
const ASSETS = 'Assets/';
const MARK = 'mark';
const ENCODER = new TextEncoder();
const DECODER = new TextDecoder('utf-8', { fatal: true });
const SPACES = { srgb: Color.gamuts.sRGB.space, 'display-p3': Color.gamuts.P3.space, 'extended-srgb': Color.gamuts.sRGB.space };
const SHAPES = { circles: ['watchOS'], squares: ['iOS', 'macOS'] } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Weights = Schema.Struct(Struct.Record(['extent', 'stroke'], Schema.Finite.check(Schema.isGreaterThan(0))));
const Alpha = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const Tone = Schema.Union([
    Schema.TemplateLiteralParser([Schema.Literals(Struct.keys(SPACES)), ':', Schema.Finite, ',', Schema.Finite, ',', Schema.Finite, ',', Alpha]).pipe(
        Schema.decodeTo(
            Schema.toType(Color),
            SchemaTransformation.transform({
                decode: (parts) => Color.of(SPACES[parts[0]], [parts[2], parts[4], parts[6]], parts[8]),
                encode: (color) => {
                    const spelling = Match.value({ srgb: color.inGamut(SPACES.srgb), p3: color.inGamut(SPACES['display-p3']) }).pipe(
                        Match.when({ srgb: true }, () => 'srgb' as const),
                        Match.when({ p3: true }, () => 'display-p3' as const),
                        Match.orElse(() => 'extended-srgb' as const),
                    );
                    const [red, green, blue] = color.to(SPACES[spelling]).coords;
                    return [spelling, ':', red ?? 0, ',', green ?? 0, ',', blue ?? 0, ',', color.alpha ?? 1] as const;
                },
            }),
        ),
    ),
    Schema.TemplateLiteralParser([Schema.Literals(['gray', 'extended-gray']), ':', Schema.Finite, ',', Alpha]).pipe(
        Schema.decodeTo(Schema.toType(Color), {
            decode: SchemaGetter.transform((parts) => Color.of(SPACES.srgb, [parts[2], parts[2], parts[2]], parts[4])),
            encode: SchemaGetter.forbiddenEncoding,
        }),
    ),
]);
const Appearance = Schema.Literals(['light', 'dark', 'tinted']);
const Idiom = Schema.Literals(['square', ...Record.values(SHAPES).flat()]);
const Fill = Schema.Union([
    Schema.Literals(['automatic', 'none', 'system-light', 'system-dark']),
    Schema.Struct({ solid: Tone }),
    Schema.Struct({ 'automatic-gradient': Tone }),
    Schema.Struct({ 'linear-gradient': Schema.Tuple([Tone, Tone]), orientation: Schema.optionalKey(Schema.Struct({ start: Point, stop: Point })) }),
]);
const Position = Schema.Struct({ scale: Schema.Finite, 'translation-in-points': Schema.Tuple([Schema.Finite, Schema.Finite]) });
const specialized = <const Key extends string, Value extends Schema.Constraint>(key: Key, value: Value) => ({
    ...Struct.Record([key], Schema.optionalKey(value)),
    ...Struct.Record([`${key}-specializations` as const], Schema.Struct({ appearance: Schema.optionalKey(Appearance), idiom: Schema.optionalKey(Idiom), value }).pipe(Schema.Array, Schema.optionalKey)),
});
const Compositing = {
    ...specialized('hidden', Schema.Boolean),
    ...specialized('opacity', Schema.Finite),
    ...specialized('blend-mode', Schema.Literals(['normal', 'plus-lighter', 'plus-darker', 'overlay', 'multiply', 'soft-light', 'hard-light', 'darken', 'lighten', 'screen'])),
    ...specialized('position', Position),
};
class Layer extends Schema.Opaque<Layer>()(
    Schema.Struct({
        name: Schema.optionalKey(Schema.String),
        ...specialized('image-name', Schema.NonEmptyString),
        ...specialized('glass', Schema.Boolean),
        ...specialized('fill', Fill),
        ...Compositing,
    }),
) {}
const Group = Schema.Struct({
    name: Schema.optionalKey(Schema.String),
    layers: Schema.Array(Layer),
    ...Compositing,
    ...specialized('shadow', Schema.Struct({ kind: Schema.Literals(['none', 'neutral', 'layer-color']), opacity: Schema.Finite })),
    ...specialized('translucency', Schema.Struct({ enabled: Schema.Boolean, value: Schema.Finite })),
    ...specialized('specular', Schema.Boolean),
    ...specialized('lighting', Schema.Literals(['individual', 'combined'])),
    ...specialized('blur-material', Schema.NullOr(Schema.Finite)),
});
const Document = Schema.Struct({
    ...specialized('fill', Fill),
    groups: Schema.Array(Group),
    'supported-platforms': Schema.optionalKey(Schema.Struct(Record.map(SHAPES, (platforms) => Schema.optionalKey(Schema.Union([Schema.Literal('shared'), Schema.Array(Schema.Literals(platforms))]))))),
    'color-space-for-untagged-svg-colors': Schema.optionalKey(Schema.Literals(['display-p3'])),
});
const Json = Schema.fromJsonString(Document, { space: 2 });
const AssetPath = Schema.TemplateLiteralParser([ASSETS, Schema.NonEmptyString]);
const isTheme = Schema.is(Theme);
const isColor = Schema.is(Color);
const toneEquivalence = Option.makeEquivalence(
    Equivalence.Struct({
        light: Equivalence.make((left: Color, right: Color) => left.equals(right)),
        dark: Option.makeEquivalence(Equivalence.make((left: Color, right: Color) => left.equals(right))),
    }),
);

class IconComposer extends Schema.Class<IconComposer, { readonly brand: unique symbol }>('IconComposer')({
    document: Document,
    assets: Schema.Record(Schema.NonEmptyString, Schema.Uint8Array),
}) {
    // --- [SCHEMAS]

    static readonly Document = Document;
    static readonly Color = Tone;

    // --- [CONSTRUCTORS]

    static readonly build = Effect.fn('IconComposer.build')(function* (icon: Icon, { extent, stroke, theme, background }: { readonly extent: number; readonly stroke: number; readonly theme?: Theme | typeof Theme.Schemes.Type; readonly background?: Color | { readonly light: Color; readonly dark: Color } }) {
        const subject = Master.subject(icon.largest);
        yield* decodeWeights({ extent, stroke }).pipe(Effect.mapError(IconographyError.from({ _tag: 'Attribute', name: Number.isFinite(extent) && extent > 0 ? 'stroke' : 'extent', value: `${Number.isFinite(extent) && extent > 0 ? stroke : extent}` }, subject)));
        const ink = yield* (yield* Renderer).ink(icon);
        const scale = extent / ink.canvas.width;
        const widths = Array.dedupe(Array.filterMap(ink.layers, Filter.tagged('Stroke')).map(({ stroke: { width } }) => width));
        const weighted = yield* widths.length > 1
            ? IconographyError.of({ _tag: 'Conflict', key: 'stroke-width' }, subject)
            : Effect.succeed(Array.head(widths).pipe(Option.match({ onNone: () => ink, onSome: (reference) => ink.mapStrokes((held) => Stroke.make({ ...held, width: (held.width * stroke * ink.canvas.width) / reference })) })));
        const schemes = Option.map(Option.fromUndefinedOr(theme), (given) => schemed(given, isTheme));
        const toned = yield* Effect.forEach(weighted.layers, (layer) => {
            const role = Ink.Layer.match(layer, { Stroke: () => 'stroke' as const, Fill: () => 'fill' as const, Text: () => 'fill' as const });
            const painted = (part?: string) => Effect.succeed({ layer, tone: Option.map(schemes, ({ light, dark }): Schemed<Color> => ({ light: light.tone(role, part), dark: Option.map(dark, (scheme) => scheme.tone(role, part)) })) });
            return Ink.Paint.match(layer.paint, {
                Current: () => painted(),
                Part: ({ name }) => painted(name),
                Fixed: () => Effect.succeed({ layer, tone: Option.none<Schemed<Color>>() }),
                Server: ({ kind }) => IconographyError.of({ _tag: 'Unsupported', format: 'icon', variant: kind }, subject),
            });
        });
        const runs = Array.match(toned, { onEmpty: (): readonly Array.NonEmptyReadonlyArray<(typeof toned)[number]>[] => [], onNonEmpty: (all) => Array.groupWith(all, (left, right) => toneEquivalence(left.tone, right.tone)) });
        const translation = Option.match(weighted.filled().extent(), { onNone: () => Point.zero, onSome: ({ centroid }) => Point.scale(Point.subtract(ink.canvas.center, centroid), scale) });
        const assets = yield* Effect.forEach(runs, (run, index) => {
            const stem = Predicate.isTupleOf(runs, 1) ? MARK : `${MARK} ${index + 1}`;
            const svg = Ink.make({ canvas: ink.canvas, layers: run.map(Struct.get('layer')) })
                .filled()
                .toSvg();
            return Stream.fromIterable(Xml.toEvents({ ...svg, attributes: { ...svg.attributes, ...Record.map(ink.canvas.size, String) } })).pipe(
                Stream.pipeThroughChannel(Xml.encode()),
                Stream.mkUint8Array,
                Effect.orDie,
                Effect.zip(encodeMasterName(MasterFile.make({ stem, size: Option.none() })).pipe(Effect.orDie)),
                Effect.map(([bytes, file]) => ({ stem, file, tone: Array.headNonEmpty(run).tone, bytes })),
            );
        });
        return IconComposer.make({
            document: {
                ...UndefinedOr.match(background, { onUndefined: () => ({}), onDefined: (given) => fills(schemed(given, isColor)) }),
                groups: [
                    {
                        layers: Array.reverse(assets).map(({ stem, file, tone }) => ({
                            name: stem,
                            'image-name': file,
                            position: { scale, 'translation-in-points': Point.toTuple(translation) },
                            ...Option.match(tone, { onNone: () => ({}), onSome: fills }),
                        })),
                    },
                ],
            },
            assets: Record.fromIterableWith(assets, ({ file, bytes }) => [file, bytes]),
        });
    });

    static readonly decode = Effect.fn('IconComposer.decode')(function* (files: Record.ReadonlyRecord<string, Uint8Array>) {
        const malformed = IconographyError.from({ _tag: 'Malformed', format: 'icon' }, DOCUMENT);
        const json = yield* Effect.fromOption(Record.get(files, DOCUMENT), IconographyError.from({ _tag: 'Missing', names: [DOCUMENT] }, DOCUMENT));
        const document = yield* Effect.try({ try: () => DECODER.decode(json), catch: malformed }).pipe(Effect.flatMap((text) => decodeIconDocument(text).pipe(Effect.mapError(malformed))));
        const assets = Record.fromEntries(Array.filterMap(Record.toEntries(files), ([path, bytes]) => Result.map(decodeAssetPath(path), ([, name]) => [name, bytes] as const)));
        const named = document.groups.flatMap(({ layers }) => layers.flatMap((layer) => [...Option.toArray(Option.fromUndefinedOr(layer['image-name'])), ...(layer['image-name-specializations'] ?? []).map(Struct.get('value'))]));
        yield* Option.some(Array.dedupe(named).filter((name) => !Record.has(assets, name))).pipe(
            Option.filter(Array.isArrayNonEmpty),
            Option.map((names) => IconographyError.of({ _tag: 'Missing', names }, DOCUMENT)),
            Effect.transposeOption,
        );
        return IconComposer.make({ document, assets });
    });

    // --- [SERIALIZATION]

    files(): Effect.Effect<Record.ReadonlyRecord<string, Uint8Array>> {
        return encodeIconDocument(this.document).pipe(
            Effect.orDie,
            Effect.map((json) => ({ [DOCUMENT]: ENCODER.encode(json), ...Record.mapKeys(this.assets, (name) => `${ASSETS}${name}`) })),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const schemed = <A>(value: A | { readonly light: A; readonly dark: A }, single: (input: unknown) => input is A): Schemed<A> => (single(value) ? { light: value, dark: Option.none() } : { light: value.light, dark: Option.some(value.dark) });

const fills = ({ light, dark }: Schemed<Color>): Pick<Layer, 'fill' | 'fill-specializations'> => ({
    fill: { solid: light },
    ...Option.match(dark, { onNone: () => ({}), onSome: (color) => ({ 'fill-specializations': [{ appearance: 'dark' as const, value: { solid: color } }] }) }),
});

const decodeWeights = Schema.decodeEffect(Weights);
const encodeMasterName = Schema.encodeEffect(MasterFile.Name);
const decodeIconDocument = Schema.decodeEffect(Json);
const decodeAssetPath = Schema.decodeUnknownResult(AssetPath);
const encodeIconDocument = Schema.encodeEffect(Json);

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconComposer };
