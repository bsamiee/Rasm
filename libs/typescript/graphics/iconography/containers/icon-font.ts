import type { Color } from '@rasm/color/color';
import type { Box } from '@rasm/vector/primitives/box';
import { Transform } from '@rasm/vector/primitives/transform';
import { Region } from '@rasm/vector/region';
import { Array, Data, Effect, Equal, Match, Number, Option, Order, Predicate, Record, Schema, Struct } from 'effect';
import { IconographyError } from '#/errors';
import { Ink } from '#/rendition/ink';
import { Theme } from '#/rendition/theme';
import { Font, Glyph, Path } from '#opentype';

// --- [VALUES] --------------------------------------------------------------------------

const GLYPHS = 0xff_ff;
const COMPONENTS = 64;
const HEAD = 0x68_65_61_64;

// --- [TYPES] ---------------------------------------------------------------------------

type Entry = Data.TaggedEnum<{ Part: { readonly name: string; readonly role: keyof Pick<typeof Theme.Part.Type, 'fill' | 'stroke'>; readonly opacity: number }; Fixed: { readonly color: Color; readonly opacity: number } }>;

const Entry = Data.taggedEnum<Entry>();
const Name = Theme.Finding.cases.Contrast.fields.part.value;
const Codepoint = Schema.Int.check(Schema.makeFilter((point: number) => Option.exists(Option.liftThrowable(String.fromCodePoint)(point), (text) => /^\p{Co}$/v.test(text)), { expected: 'Private Use Area code point' }));

class IconFont extends Schema.Class<IconFont, { readonly brand: unique symbol }>('IconFont')({ bytes: Schema.Uint8Array, glyphs: Schema.Record(Name, Schema.Option(Codepoint)), palettes: Schema.Array(Schema.Literals(Struct.keys(Theme.Schemes.fields))) }) {
    static readonly build = Effect.fn('IconFont.build')(function* (glyphs: Record.ReadonlyRecord<string, Ink>, { family, theme, codepoints = {} }: { readonly family: string; readonly theme: Theme | typeof Theme.Schemes.Type; readonly codepoints?: Record.ReadonlyRecord<string, number> }) {
        yield* decodeFamily(family).pipe(Effect.mapError(IconographyError.from({ _tag: 'Attribute', name: 'family', value: family }, 'font')));
        const icons = yield* Effect.forEach(
            Array.sortWith(Record.toEntries(glyphs), ([name]) => name, Order.String),
            Effect.fnUntraced(function* ([name, ink]: readonly [string, Ink]) {
                const decoded = yield* decodeName(name).pipe(Effect.mapError(IconographyError.from({ _tag: 'Attribute', name: 'glyph', value: name }, name)));
                const components = codePoints(decoded).length;
                yield* components > COMPONENTS ? IconographyError.of({ _tag: 'Bounds', quantity: 'ligature components', received: components, minimum: 1, maximum: COMPONENTS }, name) : Effect.void;
                const codepoint = yield* Record.get(codepoints, name).pipe(
                    Option.map((value) => decodeCodepoint(value).pipe(Effect.mapError(IconographyError.from({ _tag: 'Attribute', name: 'codepoint', value: `${value}` }, name)))),
                    Effect.transposeOption,
                );
                const drawn = yield* Effect.forEach(ink.layers, (layer) => {
                    const { region, role } = Ink.Layer.match(layer, { Fill: (fill) => ({ region: fill.region, role: 'fill' as const }), Text: (text) => ({ region: text.region, role: 'fill' as const }), Stroke: ({ path, stroke }) => ({ region: stroke.outline(path), role: 'stroke' as const }) });
                    return Ink.Paint.match(layer.paint, {
                        Current: () => (layer.opacity < 1 ? IconographyError.of({ _tag: 'Unsupported', format: 'otf', variant: 'opacity' }, name) : Effect.void).pipe(Effect.as({ key: Option.none<Entry>(), region })),
                        Part: (part) => Effect.succeed({ key: Option.some(Entry.Part({ name: part.name, role, opacity: layer.opacity })), region }),
                        Fixed: ({ color }) => Effect.succeed({ key: Option.some(Entry.Fixed({ color, opacity: layer.opacity })), region }),
                        Server: ({ kind }) => IconographyError.of({ _tag: 'Unsupported', format: 'otf', variant: kind }, name),
                    });
                });
                const groups = Array.match(drawn, {
                    onEmpty: (): readonly (typeof drawn)[number][] => [],
                    onNonEmpty: (all) => Array.groupWith(all, (left, right) => Equal.equals(left.key, right.key)).map((group) => ({ key: Array.headNonEmpty(group).key, region: Region.unionAll(Array.map(group, Struct.get('region'))) })),
                });
                return { name: decoded, ink, codepoint, groups, silhouette: Array.match(groups, { onEmpty: () => Region.empty, onNonEmpty: (all) => Region.unionAll(Array.map(all, Struct.get('region'))) }) };
            }),
        ).pipe(Effect.flatMap((all) => Effect.fromOption(Option.liftPredicate(all, Array.isReadonlyArrayNonEmpty), IconographyError.from({ _tag: 'Missing', names: ['glyph'] }, family))));
        const points = icons.flatMap(({ codepoint }) => Option.toArray(codepoint));
        yield* Effect.transposeOption(Array.findFirst(points, (point, index) => points.indexOf(point) !== index).pipe(Option.map((point) => IconographyError.of({ _tag: 'Conflict', key: `${point}` }, family))));
        const characters = Array.sort(Array.dedupe(icons.flatMap(({ name }) => codePoints(name))), Order.Number);
        const used = Array.dedupe(icons.flatMap(({ groups }) => groups.flatMap(({ key }) => Option.toArray(key))));
        const entries = [...Array.sort(used.filter(Entry.$is('Part')), Order.Struct({ name: Order.String, role: Order.String, opacity: Order.Number })), ...used.filter(Entry.$is('Fixed'))];
        const base = 1 + characters.length;
        const [count, placed] = Array.mapAccum(icons, base + icons.length, (next, icon, index) => {
            const own = Predicate.isTupleOf(icon.groups, 1) ? [] : icon.groups;
            const layers = icon.groups.map(({ key }, layer) => ({ glyph: Array.isReadonlyArrayEmpty(own) ? base + index : next + layer, paletteIndex: Option.match(key, { onNone: () => 0xff_ff, onSome: (entry) => entries.findIndex((held) => Equal.equals(held, entry)) }) }));
            return [next + own.length, { ...icon, glyph: base + index, own, layers }] as const;
        });
        yield* count > GLYPHS ? IconographyError.of({ _tag: 'Bounds', quantity: 'glyphs', received: count, minimum: 1, maximum: GLYPHS }, family) : Effect.void;
        const { themes, schemes } = Match.value(theme).pipe(
            Match.when(isTheme, (one) => ({ themes: Array.of(one), schemes: [] })),
            Match.orElse((pair) => ({ themes: Struct.keys(Theme.Schemes.fields).map((scheme) => pair[scheme]), schemes: Struct.keys(Theme.Schemes.fields) })),
        );
        const color = Option.match(Option.liftPredicate(entries, Array.isReadonlyArrayNonEmpty), {
            onNone: () => ({ palettes: [], records: [], schemes: [] }),
            onSome: (held) => ({
                palettes: themes.map((painted) =>
                    held.map((entry) => {
                        const toned = Entry.$match(entry, { Part: ({ name, role }) => painted.tone(role, name), Fixed: ({ color: fixed }) => fixed });
                        return toned.withAlpha((toned.alpha ?? 1) * entry.opacity).toHex();
                    }),
                ),
                records: placed.filter(({ layers }) => Array.isReadonlyArrayNonEmpty(layers)),
                schemes,
            }),
        });
        const width = Number.ReducerMax.combineAll(icons.map(({ ink }) => ink.canvas.width));
        const unitsPerEm = Math.round(width * 10 ** Math.floor(Math.log10(16_384 / width)));
        const ligatures = Array.sortWith(placed, ({ name }) => name.length, Order.flip(Order.Number)).map(({ name, glyph }) => ({ sub: codePoints(name).map((point) => 1 + characters.indexOf(point)), by: glyph }));
        const bytes = yield* Effect.try({
            try: () => {
                const font = new Font({
                    familyName: family,
                    styleName: 'Regular',
                    unitsPerEm,
                    ascender: Math.round(Number.ReducerMax.combineAll(icons.map(({ ink: { canvas } }) => (canvas.height * unitsPerEm) / canvas.width))),
                    descender: 0,
                    createdTimestamp: Date.UTC(1904, 0) / 1000,
                    glyphs: [
                        new Glyph({ name: '.notdef', advanceWidth: unitsPerEm }),
                        ...characters.map((point) => new Glyph({ name: `uni${point.toString(16).toUpperCase().padStart(4, '0')}`, unicode: point, advanceWidth: 0 })),
                        ...placed.map(({ name, codepoint, ink, silhouette }) => new Glyph({ name, unicode: Option.getOrUndefined(codepoint), advanceWidth: unitsPerEm, path: outline(ink.canvas, unitsPerEm, silhouette) })),
                        ...placed.flatMap(({ name, ink, own }) => own.map(({ region }, layer) => new Glyph({ name: `${name}.${layer}`, advanceWidth: unitsPerEm, path: outline(ink.canvas, unitsPerEm, region) }))),
                    ],
                });
                color.palettes.forEach((colors) => {
                    font.palettes.add(colors);
                });
                color.records.forEach(({ glyph, layers }) => {
                    font.layers.add(glyph, layers);
                });
                ligatures.forEach((ligature) => {
                    font.substitution.add('liga', ligature);
                });
                const written = font.toArrayBuffer();
                const view = new DataView(written);
                const record = Array.makeBy(view.getUint16(4), (index) => 12 + 16 * index).find((at) => view.getUint32(at) === HEAD) ?? 0;
                const head = view.getUint32(record + 8);
                const modified = view.getUint32(head + 28) + view.getUint32(head + 32);
                view.setBigUint64(head + 28, 0n);
                view.setUint32(record + 4, view.getUint32(record + 4) - modified);
                view.setUint32(head + 8, view.getUint32(head + 8) + 2 * modified);
                return new Uint8Array(written);
            },
            catch: IconographyError.from({ _tag: 'Malformed', format: 'otf' }, family),
        });
        return IconFont.make({ bytes, glyphs: Record.fromEntries(icons.map(({ name, codepoint }) => [name, codepoint])), palettes: color.schemes });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const codePoints = (text: string): readonly number[] => Array.fromIterable(text).flatMap((character) => Option.toArray(Option.fromUndefinedOr(character.codePointAt(0))));

const outline = (canvas: Box, unitsPerEm: number, region: Region): Path => {
    const scale = unitsPerEm / canvas.width;
    return Path.fromSVG(region.path.transform(Transform.make({ a: scale, b: 0, c: 0, d: -scale, e: -canvas.minX * scale, f: canvas.maxY * scale })).toSvg(0), { flipY: false, optimize: false });
};

const decodeFamily = Schema.decodeEffect(Schema.NonEmptyString);
const decodeName = Schema.decodeEffect(Name);
const decodeCodepoint = Schema.decodeEffect(Codepoint);
const isTheme = Schema.is(Theme);

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconFont };
