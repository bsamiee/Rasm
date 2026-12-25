import { Color } from '@rasm/color/color';
import { AdaptiveColor } from '@rasm/color/theme/adaptive';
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
const SPACES = { srgb: Color.gamuts.sRGB.space, 'display-p3': Color.gamuts.P3.space, 'extended-srgb': Color.gamuts.sRGB.space };
const SHAPES = { circles: ['watchOS'], squares: ['iOS', 'macOS'] } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Weight = Schema.Finite.check(Schema.isGreaterThan(0));
const Options = Schema.Struct({ extent: Weight, stroke: Weight, theme: Schema.optionalKey(IconTheme.Input), background: Schema.optionalKey(AdaptiveColor.Input) });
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
                    return [spelling, ':', red ?? 0, ',', green ?? 0, ',', blue ?? 0, ',', color.alpha ?? 0] as const;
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
const withSpecializations = <const Key extends string, Value extends Schema.Constraint>(key: Key, value: Value) => ({
    ...Struct.Record([key], Schema.optionalKey(value)),
    ...Struct.Record([`${key}-specializations` as const], Schema.Struct({ appearance: Schema.optionalKey(Appearance), idiom: Schema.optionalKey(Idiom), value }).pipe(Schema.Array, Schema.optionalKey)),
});
const Compositing = {
    ...withSpecializations('hidden', Schema.Boolean),
    ...withSpecializations('opacity', Schema.Finite),
    ...withSpecializations('blend-mode', Schema.Literals(['normal', 'plus-lighter', 'plus-darker', 'overlay', 'multiply', 'soft-light', 'hard-light', 'darken', 'lighten', 'screen'])),
    ...withSpecializations('position', Position),
};
const Layer = Schema.Struct({ name: Schema.optionalKey(Schema.String), ...withSpecializations('image-name', Schema.NonEmptyString), ...withSpecializations('glass', Schema.Boolean), ...withSpecializations('fill', Fill), ...Compositing });
const Group = Schema.Struct({
    name: Schema.optionalKey(Schema.String),
    layers: Schema.Array(Layer),
    ...Compositing,
    ...withSpecializations('shadow', Schema.Struct({ kind: Schema.Literals(['none', 'neutral', 'layer-color']), opacity: Schema.Finite })),
    ...withSpecializations('translucency', Schema.Struct({ enabled: Schema.Boolean, value: Schema.Finite })),
    ...withSpecializations('specular', Schema.Boolean),
    ...withSpecializations('lighting', Schema.Literals(['individual', 'combined'])),
    ...withSpecializations('blur-material', Schema.NullOr(Schema.Finite)),
});
const Document = Schema.Struct({
    ...withSpecializations('fill', Fill),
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

    static readonly create = Effect.fn('IconComposer.create')(function* (icon: IconFamily, options: typeof Options.Type) {
        const { subject } = icon.select();
        const { extent, stroke, theme, background } = yield* Effect.mapError(decodeOptions(options), IconographyError.from({ _tag: 'Attribute', name: 'options' }, subject));
        const ink = yield* Renderer.use((renderer) => renderer.ink(icon));
        const scale = extent / ink.canvas.width;
        const [width, ...others] = Array.dedupe(Array.filterMap(ink.layers, Filter.tagged('Stroke')).map((layer) => layer.stroke.width));
        yield* others.length > 0 ? IconographyError.of({ _tag: 'Conflict', key: 'stroke-width' }, subject) : Effect.void;
        const scaledInk = width === undefined ? ink : ink.mapStrokes((original) => Stroke.make({ ...original, width: (original.width * stroke * ink.canvas.width) / width }));
        const layerPaints = yield* Effect.forEach(scaledInk.layers, (layer) => {
            const role = Ink.Layer.guards.Stroke(layer) ? 'stroke' : 'fill';
            const paintFromTheme = (part?: string) => Effect.succeed({ layer, paint: fills(theme?.colorOf(role, part)) });
            return Ink.Paint.match(layer.paint, { Current: () => paintFromTheme(), Part: ({ name }) => paintFromTheme(name), Fixed: () => Effect.succeed({ layer, paint: {} }), Server: ({ kind }) => IconographyError.of({ _tag: 'Unsupported', format: 'icon', variant: kind }, subject) });
        });
        const runs = Array.isArrayNonEmpty(layerPaints) ? Array.groupWith(layerPaints, (left, right) => Equal.equals(left.paint, right.paint)) : [];
        const translation = Option.match(scaledInk.outlineStrokes().metrics(), { onNone: () => Point.zero, onSome: ({ centroid }) => Point.scale(Point.subtract(ink.canvas.center, centroid), scale) });
        const layers = yield* Effect.forEach(runs, (run, index) => {
            const name = runs.length === 1 ? 'mark' : `mark ${index + 1}`;
            const svg = Ink.make({ ...ink, layers: run.map(Struct.get('layer')) })
                .outlineStrokes()
                .toSvg();
            return Effect.map(Master.serialize({ ...svg, attributes: { ...svg.attributes, ...Record.map(ink.canvas.size, String) } }), (source) => ({ name, file: `${name}.svg`, paint: Array.headNonEmpty(run).paint, source }));
        });
        return IconComposer.make({
            document: { ...fills(background), groups: [{ layers: Array.reverse(layers).map(({ name, file, paint }) => ({ name, 'image-name': file, position: { scale, 'translation-in-points': Point.toTuple(translation) }, ...paint })) }] },
            assets: Record.fromIterableWith(layers, ({ file, source }) => [file, new TextEncoder().encode(source)]),
        });
    });

    static readonly decode = (files: Record.ReadonlyRecord<string, Uint8Array>): Result.Result<IconComposer, IconographyError> =>
        Result.gen(function* () {
            const malformed = IconographyError.from({ _tag: 'Malformed', format: 'icon' }, DOCUMENT);
            const json = yield* Result.fromOption(Record.get(files, DOCUMENT), IconographyError.from({ _tag: 'Missing', names: [DOCUMENT] }, DOCUMENT));
            const text = yield* Result.try({ try: () => new TextDecoder('utf-8', { fatal: true }).decode(json), catch: malformed });
            const document = yield* Result.mapError(decodeDocument(text), malformed);
            const assets = Record.fromEntries(Array.filterMap(Record.toEntries(files), ([path, bytes]) => Result.map(decodeAssetPath(path), ([, name]) => [name, bytes] as const)));
            const imageNames = document.groups.flatMap(({ layers }) => layers.flatMap((layer) => [...Array.fromNullishOr(layer['image-name']), ...(layer['image-name-specializations'] ?? []).map(Struct.get('value'))]));
            const missingAssets = Array.difference(Array.dedupe(imageNames), Record.keys(assets));
            yield* Array.isArrayNonEmpty(missingAssets) ? Result.fail(IconographyError.of({ _tag: 'Missing', names: missingAssets }, DOCUMENT)) : Result.void;
            return IconComposer.make({ document, assets });
        });

    files(): Record.ReadonlyRecord<string, Uint8Array> {
        return { [DOCUMENT]: new TextEncoder().encode(encodeDocument(this.document)), ...Record.mapKeys(this.assets, (name) => encodeAssetPath([AssetPath.parts[0], name])) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fills = (paint: AdaptiveColor | undefined): Pick<typeof Layer.Type, 'fill' | 'fill-specializations'> => ({ ...UndefinedOr.map(paint, ({ light, dark, isAdaptive }) => ({ fill: { solid: light }, ...(isAdaptive && { 'fill-specializations': [{ appearance: 'dark' as const, value: { solid: dark } }] }) })) });

const decodeOptions = Schema.decodeUnknownEffect(Schema.toType(Options));
const decodeDocument = Schema.decodeResult(Json);
const encodeDocument = Schema.encodeSync(Json);
const decodeAssetPath = Schema.decodeUnknownResult(AssetPath);
const encodeAssetPath = Schema.encodeSync(AssetPath);

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconComposer };
