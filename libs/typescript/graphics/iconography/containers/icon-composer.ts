import { Color } from '@rasm/color/color';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Effect, Equal, Filter, Match, Option, Record, Result, Schema, SchemaGetter, SchemaTransformation, Struct, UndefinedOr } from 'effect';
import { IconographyError } from '#/errors';
import type { IconFamily } from '#/family';
import { Ink } from '#/rendering/ink';
import { Renderer } from '#/rendering/renderer';
import { IconTheme } from '#/rendering/theme';
import { Master } from '#/source/master';

// --- [VALUES] --------------------------------------------------------------------------

const DOCUMENT = 'icon.json';
const ENCODER = new TextEncoder();
const DECODER = new TextDecoder('utf-8', { fatal: true });
const SPACES = { srgb: Color.gamuts.sRGB.space, 'display-p3': Color.gamuts.P3.space, 'extended-srgb': Color.gamuts.sRGB.space };
const SHAPES = { circles: ['watchOS'], squares: ['iOS', 'macOS'] } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Weight = Schema.Finite.check(Schema.isGreaterThan(0));
const Options = Schema.Struct({ extent: Weight, stroke: Weight, ...Struct.Record(['theme', 'dark'], Schema.optionalKey(IconTheme)), ...Struct.Record(['background', 'darkBackground'], Schema.optionalKey(Color.FromInput)) });
const Alpha = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const DocumentColor = Schema.Union([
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
    Schema.TemplateLiteralParser([Schema.Literals(['gray', 'extended-gray']), ':', Schema.Finite, ',', Alpha]).pipe(Schema.decodeTo(Schema.toType(Color), { decode: SchemaGetter.transform((parts) => Color.of(SPACES.srgb, [parts[2], parts[2], parts[2]], parts[4])), encode: SchemaGetter.forbiddenEncoding })),
]);
const Appearance = Schema.Literals(['light', 'dark', 'tinted']);
const Idiom = Schema.Literals(['square', ...Record.values(SHAPES).flat()]);
const Fill = Schema.Union([
    Schema.Literals(['automatic', 'none', 'system-light', 'system-dark']),
    Schema.Struct({ solid: DocumentColor }),
    Schema.Struct({ 'automatic-gradient': DocumentColor }),
    Schema.Struct({ 'linear-gradient': Schema.Tuple([DocumentColor, DocumentColor]), orientation: Schema.optionalKey(Schema.Struct({ start: Point, stop: Point })) }),
]);
const Position = Schema.Struct({ scale: Schema.Finite, 'translation-in-points': Schema.Tuple([Schema.Finite, Schema.Finite]) });
const specialized = <const Key extends string, Value extends Schema.Constraint>(key: Key, value: Value) => ({
    ...Struct.Record([key], Schema.optionalKey(value)),
    ...Struct.Record([`${key}-specializations` as const], Schema.Struct({ appearance: Schema.optionalKey(Appearance), idiom: Schema.optionalKey(Idiom), value }).pipe(Schema.Array, Schema.optionalKey)),
});
const Compositing = { ...specialized('hidden', Schema.Boolean), ...specialized('opacity', Schema.Finite), ...specialized('blend-mode', Schema.Literals(['normal', 'plus-lighter', 'plus-darker', 'overlay', 'multiply', 'soft-light', 'hard-light', 'darken', 'lighten', 'screen'])), ...specialized('position', Position) };
const Layer = Schema.Struct({ name: Schema.optionalKey(Schema.String), ...specialized('image-name', Schema.NonEmptyString), ...specialized('glass', Schema.Boolean), ...specialized('fill', Fill), ...Compositing });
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
const AssetPath = Schema.TemplateLiteralParser(['Assets/', Schema.NonEmptyString]);

class IconComposer extends Schema.Class<IconComposer, { readonly brand: unique symbol }>('IconComposer')({ document: Document, assets: Schema.Record(Schema.NonEmptyString, Schema.Uint8Array) }) {
    static readonly Document = Document;
    static readonly Color = DocumentColor;
    static readonly Options = Options;

    static readonly build = Effect.fn('IconComposer.build')(function* (icon: IconFamily, { extent, stroke, theme, dark, background, darkBackground }: typeof Options.Type) {
        const { subject } = icon.select();
        const ink = yield* Renderer.use((renderer) => renderer.ink(icon));
        const scale = extent / ink.canvas.width;
        const [width, ...others] = Array.dedupe(Array.filterMap(ink.layers, Filter.tagged('Stroke')).map((layer) => layer.stroke.width));
        yield* others.length > 0 ? IconographyError.of({ _tag: 'Conflict', key: 'stroke-width' }, subject) : Effect.void;
        const weighted = width === undefined ? ink : ink.mapStrokes((held) => Stroke.make({ ...held, width: (held.width * stroke * ink.canvas.width) / width }));
        const painted = yield* Effect.forEach(weighted.layers, (layer) => {
            const role = Ink.Layer.guards.Stroke(layer) ? 'stroke' : 'fill';
            const themed = (part?: string) => Effect.succeed({ layer, paint: fills(theme?.colorOf(role, part), dark?.colorOf(role, part)) });
            return Ink.Paint.match(layer.paint, { Current: () => themed(), Part: ({ name }) => themed(name), Fixed: () => Effect.succeed({ layer, paint: {} }), Server: ({ kind }) => IconographyError.of({ _tag: 'Unsupported', format: 'icon', variant: kind }, subject) });
        });
        const runs = Array.match(painted, { onEmpty: (): readonly Array.NonEmptyReadonlyArray<(typeof painted)[number]>[] => [], onNonEmpty: (all) => Array.groupWith(all, (left, right) => Equal.equals(left.paint, right.paint)) });
        const translation = Option.match(weighted.filled().metrics(), { onNone: () => Point.zero, onSome: ({ centroid }) => Point.scale(Point.subtract(ink.canvas.center, centroid), scale) });
        const layers = yield* Effect.forEach(runs, (run, index) => {
            const name = runs.length === 1 ? 'mark' : `mark ${index + 1}`;
            const svg = Ink.make({ canvas: ink.canvas, layers: run.map(Struct.get('layer')) })
                .filled()
                .toSvg();
            return Effect.map(Master.serialize({ ...svg, attributes: { ...svg.attributes, ...Record.map(ink.canvas.size, String) } }), (source) => ({ name, file: `${name}.svg`, paint: Array.headNonEmpty(run).paint, source }));
        });
        return IconComposer.make({
            document: { ...fills(background, darkBackground), groups: [{ layers: Array.reverse(layers).map(({ name, file, paint }) => ({ name, 'image-name': file, position: { scale, 'translation-in-points': Point.toTuple(translation) }, ...paint })) }] },
            assets: Record.fromIterableWith(layers, ({ file, source }) => [file, ENCODER.encode(source)]),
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

    files(): Effect.Effect<Record.ReadonlyRecord<string, Uint8Array>> {
        return encodeIconDocument(this.document).pipe(
            Effect.orDie,
            Effect.map((json) => ({ [DOCUMENT]: ENCODER.encode(json), ...Record.mapKeys(this.assets, (name) => encodeAssetPath([AssetPath.parts[0], name])) })),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fills = (light: Color | undefined, dark: Color | undefined): Pick<typeof Layer.Type, 'fill' | 'fill-specializations'> => ({ ...UndefinedOr.map(light, (solid) => ({ fill: { solid } })), ...UndefinedOr.map(dark, (solid) => ({ 'fill-specializations': [{ appearance: 'dark' as const, value: { solid } }] })) });

const decodeIconDocument = Schema.decodeEffect(Json);
const decodeAssetPath = Schema.decodeUnknownResult(AssetPath);
const encodeAssetPath = Schema.encodeSync(AssetPath);
const encodeIconDocument = Schema.encodeEffect(Json);

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconComposer };
