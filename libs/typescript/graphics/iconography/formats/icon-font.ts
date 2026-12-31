import type { Color } from '@rasm/color/color';
import type { Box } from '@rasm/vector/primitives/box';
import { Transform } from '@rasm/vector/primitives/transform';
import { Region } from '@rasm/vector/region';
import { Array, Data, Equal, HashMap, Number, Option, Order, Predicate, Record, Result, Schema, Struct } from 'effect';
import { IconographyError } from '#/errors';
import { Ink } from '#/rendering/ink';
import { IconTheme } from '#/rendering/theme';
import { Font, Glyph, Path } from '#opentype';

// --- [VALUES] --------------------------------------------------------------------------

const HEAD = 0x68_65_61_64;
const MAX_COMPONENTS = 64;
const MAX_GLYPHS = 0xff_ff;

// --- [TYPES] ---------------------------------------------------------------------------

type Entry = Data.TaggedEnum<{ Part: { readonly name: string; readonly role: keyof Pick<typeof IconTheme.Part.Type, 'fill' | 'stroke'>; readonly opacity: number }; Fixed: { readonly color: Color; readonly opacity: number } }>;
const Entry = Data.taggedEnum<Entry>();

const Codepoint = Schema.Int.check(Schema.makeFilter((point: number) => Option.exists(Option.liftThrowable(String.fromCodePoint)(point), (text) => /^\p{Co}$/v.test(text)), { expected: 'Private Use Area code point' }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const iconFont = (
    glyphs: Record.ReadonlyRecord<string, Ink>,
    { family, theme, codepoints = {}, style = 'Regular' }: { readonly family: string; readonly theme: IconTheme; readonly codepoints?: Record.ReadonlyRecord<string, number>; readonly style?: string },
): Result.Result<{ readonly bytes: Uint8Array; readonly codepoints: Record.ReadonlyRecord<string, number>; readonly paletteModes: IconTheme['modes'] }, IconographyError> =>
    Result.gen(function* () {
        yield* Result.mapError(decodeFamily(family), IconographyError.from({ _tag: 'Attribute', name: 'family', value: family }, 'icon font'));
        yield* Record.isEmptyReadonlyRecord(glyphs) ? Result.fail(IconographyError.of({ _tag: 'Missing', names: ['glyph'] }, family)) : Result.void;
        const sortedGlyphs = Array.sortWith(Record.toEntries(glyphs), ([name]) => name, Order.String);
        const icons = yield* Result.all(sortedGlyphs.map(([name, ink]) => iconOf(name, ink, codepoints[name])));
        const points = icons.flatMap(({ codepoint }) => Option.toArray(codepoint));
        const duplicate = new Set(points).size === points.length ? undefined : points.find((point, index) => points.indexOf(point) !== index);
        yield* duplicate === undefined ? Result.void : Result.fail(IconographyError.of({ _tag: 'Conflict', key: `${duplicate}` }, family));
        const characters = Array.sort(Array.dedupe(icons.flatMap(Struct.get('characters'))), Order.Number);
        const glyphIndex = HashMap.fromIterable(characters.map((point, index) => [point, index + 1] as const));
        const layerEntries = Array.dedupe(icons.flatMap(({ groups }) => groups.flatMap(({ entry }) => Option.toArray(entry))));
        const entries = [...Array.sort(layerEntries.filter(Entry.$is('Part')), Order.Struct({ name: Order.String, role: Order.String, opacity: Order.Number })), ...layerEntries.filter(Entry.$is('Fixed'))];
        const paletteIndex = HashMap.fromIterable(entries.map((entry, index) => [entry, index] as const));
        const base = 1 + characters.length;
        const [count, iconGlyphs] = Array.mapAccum(icons, base + icons.length, (next, icon, index) => {
            const layerGroups = Predicate.isTupleOf(icon.groups, 1) ? [] : icon.groups;
            const layers = icon.groups.map(({ entry }, layer) => ({ glyph: Array.isReadonlyArrayEmpty(layerGroups) ? base + index : next + layer, paletteIndex: Option.match(entry, { onNone: () => 0xff_ff, onSome: (layerEntry) => HashMap.getUnsafe(paletteIndex, layerEntry) }) }));
            return [next + layerGroups.length, { ...icon, glyph: base + index, layerGroups, layers }] as const;
        });
        yield* count > MAX_GLYPHS ? Result.fail(IconographyError.of({ _tag: 'Bounds', quantity: 'glyphs', received: count, minimum: 1, maximum: MAX_GLYPHS }, family)) : Result.void;
        const modes = entries.length === 0 ? [] : theme.modes;
        const palettes = modes.map((mode) =>
            entries.map((entry) => {
                const color = Entry.$match(entry, { Part: ({ name, role }) => theme.colorOf(role, name)[mode], Fixed: (fixed) => fixed.color });
                return color.withAlpha((color.alpha ?? 0) * entry.opacity).toHex();
            }),
        );
        const width = Number.ReducerMax.combineAll(icons.map(({ ink }) => ink.canvas.width));
        const unitsPerEm = Math.round(width * 10 ** Math.floor(Math.log10(16_384 / width)));
        const bytes = yield* Result.try({
            try: () => {
                const font = new Font({
                    familyName: family,
                    styleName: style,
                    unitsPerEm,
                    ascender: Math.round(Number.ReducerMax.combineAll(icons.map(({ ink: { canvas } }) => (canvas.height * unitsPerEm) / canvas.width))),
                    descender: 0,
                    createdTimestamp: Date.UTC(1904, 0) / 1000,
                    glyphs: [
                        new Glyph({ name: '.notdef', advanceWidth: unitsPerEm }),
                        ...characters.map((point) => new Glyph({ name: `uni${point.toString(16).toUpperCase().padStart(4, '0')}`, unicode: point, advanceWidth: 0 })),
                        ...iconGlyphs.map(({ name, codepoint, ink, silhouette }) => new Glyph({ name, unicode: Option.getOrUndefined(codepoint), advanceWidth: unitsPerEm, path: outline(ink.canvas, unitsPerEm, silhouette) })),
                        ...iconGlyphs.flatMap(({ name, ink, layerGroups }) => layerGroups.map(({ region }, layer) => new Glyph({ name: `${name}.${layer}`, advanceWidth: unitsPerEm, path: outline(ink.canvas, unitsPerEm, region) }))),
                    ],
                });
                palettes.forEach((colors) => {
                    font.palettes.add(colors);
                });
                iconGlyphs
                    .filter(({ layers }) => entries.length > 0 && layers.length > 0)
                    .forEach(({ glyph, layers }) => {
                        font.layers.add(glyph, layers);
                    });
                Array.sortWith(iconGlyphs, (icon) => icon.characters.length, Order.flip(Order.Number)).forEach((icon) => {
                    font.substitution.add('liga', { sub: icon.characters.map((point) => HashMap.getUnsafe(glyphIndex, point)), by: icon.glyph });
                });
                return removeModifiedDate(font.toArrayBuffer());
            },
            catch: IconographyError.from({ _tag: 'Malformed', format: 'otf' }, family),
        });
        return { bytes, paletteModes: modes, codepoints: Record.getSomes(Record.fromIterableWith(icons, ({ name, codepoint }) => [name, codepoint])) };
    });

const iconOf = (name: string, ink: Ink, point: number | undefined) =>
    Result.gen(function* () {
        yield* Result.mapError(decodeName(name), IconographyError.from({ _tag: 'Attribute', name: 'glyph', value: name }, name));
        const characters = Array.fromIterable(name).flatMap((character) => Array.fromNullishOr(character.codePointAt(0)));
        yield* characters.length > MAX_COMPONENTS ? Result.fail(IconographyError.of({ _tag: 'Bounds', quantity: 'ligature components', received: characters.length, minimum: 1, maximum: MAX_COMPONENTS }, name)) : Result.void;
        const codepoint = yield* Result.transposeMapOption(Option.fromUndefinedOr(point), (value) => Result.mapError(decodeCodepoint(value), IconographyError.from({ _tag: 'Attribute', name: 'codepoint', value: `${value}` }, name)));
        const failUnsupported = (variant: string) => Result.fail(IconographyError.of({ _tag: 'Unsupported', format: 'otf', variant }, name));
        const layerRegions = yield* Result.all(
            ink.layers.map((layer) => {
                const { opacity } = layer;
                const withEntry = (entry: Option.Option<Entry>) => Result.succeed({ entry, region: Ink.regionOf(layer) });
                return Ink.Paint.match(layer.paint, {
                    Current: () => (opacity < 1 ? failUnsupported('opacity') : withEntry(Option.none())),
                    Part: (part) => withEntry(Option.some(Entry.Part({ name: part.name, role: Ink.Layer.guards.Stroke(layer) ? 'stroke' : 'fill', opacity }))),
                    Fixed: ({ color }) => withEntry(Option.some(Entry.Fixed({ color, opacity }))),
                    Server: ({ kind }) => failUnsupported(kind),
                });
            }),
        );
        const groups = Array.isArrayNonEmpty(layerRegions) ? Array.groupWith(layerRegions, (left, right) => Equal.equals(left.entry, right.entry)).map((group) => ({ entry: Array.headNonEmpty(group).entry, region: Region.unionAll(group.map(Struct.get('region'))) })) : [];
        return { name, ink, codepoint, characters, groups, silhouette: Region.unionAll(groups.map(Struct.get('region'))) };
    });

const outline = (canvas: Box, unitsPerEm: number, region: Region): Path => {
    const scale = unitsPerEm / canvas.width;
    return Path.fromSVG(region.path.transform(Transform.make({ a: scale, b: 0, c: 0, d: -scale, e: -canvas.minX * scale, f: canvas.maxY * scale })).toSvg({ digits: 0 }), { flipY: false, optimize: false });
};

const removeModifiedDate = (font: ArrayBuffer): Uint8Array => {
    const view = new DataView(font);
    const record = Array.makeBy(view.getUint16(4), (index) => 12 + 16 * index).find((offset) => view.getUint32(offset) === HEAD) ?? 0;
    const head = view.getUint32(record + 8);
    const modified = view.getUint32(head + 28) + view.getUint32(head + 32);
    view.setBigUint64(head + 28, 0n);
    view.setUint32(record + 4, view.getUint32(record + 4) - modified);
    view.setUint32(head + 8, view.getUint32(head + 8) + 2 * modified);
    return new Uint8Array(font);
};

const decodeFamily = Schema.decodeResult(Schema.NonEmptyString);
const decodeName = Schema.decodeResult(IconTheme.PartName);
const decodeCodepoint = Schema.decodeResult(Codepoint);

// --- [EXPORTS] -------------------------------------------------------------------------

export { iconFont };
