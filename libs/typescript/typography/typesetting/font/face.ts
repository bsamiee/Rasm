import { Buffer, Direction } from '@rasm/harfbuzz/buffer';
import type { Face } from '@rasm/harfbuzz/face';
import { Font } from '@rasm/harfbuzz/font';
import { shape } from '@rasm/harfbuzz/shape';
import { StyleTag } from '@rasm/harfbuzz/types';
import { Variation } from '@rasm/harfbuzz/variation';
import { CodePointSetData, GeneralCategory, GeneralCategoryGroup, Script, ScriptWithExtensions } from '@rasm/icu/icu4x';
import { Path } from '@rasm/vector/path';
import { Array, Data, Effect, Function, Number, Option, Record, Result, Schema, Struct } from 'effect';
import { TypesettingError } from '#/errors';
import { CharacterSets } from '#/font/character-sets';
import { FontFallback } from '#/font/fallback';
import { FontInstance } from '#/font/instance';
import { FontLayout } from '#/font/layout';
import { FontMetrics } from '#/font/metrics';
import type { FontNames } from '#/font/names';
import { FontPalettes } from '#/font/palettes';
import type { StyleAttributes } from '#/font/style-attributes';
import { FontTables } from '#/font/tables';
import { Tag } from '#/font/tag';
import { CharacterStyle } from '#/style/character';

// --- [TYPES] ---------------------------------------------------------------------------

type Coordinates = Record.ReadonlyRecord<string, number>;
type Presentation = 'text' | 'emoji';

const CodePoints = Schema.Array(Schema.Finite.check(Schema.isUint32())).pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed([])));
const Unicodes = Schema.TaggedUnion({ All: {}, Text: { text: Schema.String }, Set: { codePoints: CodePoints } });
const Axis = Schema.TaggedUnion({ Pinned: { value: Schema.Finite }, Range: Struct.Record(['min', 'default', 'max'], Schema.OptionFromOptionalKey(Schema.Finite)) });
const Features = Schema.TaggedUnion({ Default: { added: Schema.Array(Tag).pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed([]))) }, Retain: {}, Only: { tags: Schema.Array(Tag) } });

const SubsetPlan = Schema.Struct({
    unicodes: Unicodes.pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(Unicodes.cases.All.make({})))),
    glyphs: CodePoints,
    glyphIds: Schema.Literals(['renumber', 'retain']).pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed('renumber'))),
    axes: Schema.Record(Tag, Axis).pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed({}))),
    features: Features.pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(Features.cases.Default.make({ added: [] })))),
    container: Schema.Literals(['sfnt', 'woff2']).pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed('woff2'))),
});

class FontFace extends Data.Class<
    Record.ReadonlyRecord<'family' | 'style' | 'fullName' | 'version' | 'postscriptName', Option.Option<string>> & {
        readonly handle: Face;
        readonly names: FontNames;
        readonly sfnt: { readonly data: Uint8Array; readonly index: number };
        readonly tables: Effect.Success<ReturnType<typeof FontTables.read>>;
        readonly styles: StyleAttributes;
        readonly axes: readonly (Record.ReadonlyRecord<'min' | 'default' | 'max' | 'value', number> & { readonly tag: string; readonly name: Option.Option<string>; readonly hidden: boolean })[];
        readonly namedInstances: readonly { readonly style: Option.Option<string>; readonly postscriptName: Option.Option<string>; readonly variations: Coordinates }[];
    }
> {
    static readonly SubsetPlan = SubsetPlan;

    readonly unitsPerEm = this.handle.upem;
    readonly glyphCount = this.handle.glyphCount();
    readonly scale = this.unitsPerEm * Number.nextPow2(1 / Path.Tolerance.binary32(this.unitsPerEm));
    readonly #axes = Record.fromIterableBy(this.axes, Struct.get('tag'));
    readonly #opened = this.#instance(CharacterStyle.of(), {}, { bold: false, slant: 0 });
    readonly layout = new FontLayout({ handle: this.handle, names: this.names });
    readonly palettes = FontPalettes.of(this.handle, this.names);
    readonly languages = FontTables.languages(this.handle);
    readonly outlines = FontTables.outlines(this.handle);

    get codePoints() {
        return CODE_POINTS(this);
    }

    get embedding() {
        return this.tables.embedding;
    }

    get monospace() {
        return this.tables.monospace;
    }

    get weight() {
        return this.#style('weight', StyleTag.WEIGHT);
    }

    get width() {
        return this.#style('width', StyleTag.WIDTH);
    }

    get italic() {
        return this.font.style(StyleTag.ITALIC);
    }

    get font() {
        return this.#opened.font;
    }

    get metrics() {
        return this.#opened.metrics;
    }

    #style(field: 'weight' | 'width', tag: string) {
        const value = this.font.style(tag);
        return Schema.is(CharacterStyle.fields[field])(value) ? value : CharacterStyle.of()[field];
    }

    name() {
        return Option.getOrElse(Option.firstSomeOf([this.postscriptName, this.fullName, this.family]), () => 'unnamed face');
    }

    em(units: number) {
        return units / this.unitsPerEm;
    }

    glyph(codePoint: number) {
        return Option.fromUndefinedOr(this.font.nominalGlyph(codePoint));
    }

    advance(codePoint: number) {
        return Option.map(this.glyph(codePoint), (glyph) => this.#opened.fromPosition(this.font.glyphHAdvance(glyph)));
    }

    height(codePoint: number) {
        return this.#opened.height(codePoint);
    }

    aspect(metric: Parameters<FontInstance['aspect']>[0]) {
        return this.#opened.aspect(metric);
    }

    baseline(tag: string, { script, language, direction }: { readonly script: string; readonly language?: string; readonly direction: Exclude<keyof typeof Direction, 'INVALID'> }) {
        return this.#opened.fromPosition(this.font.baseline(tag, Direction[direction], script, language));
    }

    covers(cluster: string, presentation?: Presentation) {
        const [base = 0, ...marks] = Array.fromIterable(cluster).map((character) => character.codePointAt(0) ?? 0);
        const selector = marks.slice(0, 1).find((point) => CodePointSetData.variationSelectorForChar(point));
        const requestedPresentation = PRESENTATIONS.get(selector ?? 0) ?? presentation;
        const composed = cluster.normalize('NFC');
        const single = composed.codePointAt(0) ?? 0;
        const holds = (point: number) => this.font.nominalGlyph(point) !== undefined;
        const ignored = (point: number) => CodePointSetData.defaultIgnorableCodePointForChar(point);
        const selected = this.font.glyph(base, selector) !== undefined || (selector !== undefined && holds(base) && (PRESENTATIONS.has(selector) || holds(selector)));
        const mapped = ((ignored(base) || selected) && marks.every((point) => ignored(point) || holds(point))) || (String.fromCodePoint(single) === composed && holds(single));
        return cluster.length === 0 || (mapped && (requestedPresentation === undefined || this.#colors(cluster) === (requestedPresentation === 'emoji')));
    }

    #colors(cluster: string) {
        const buffer = new Buffer();
        buffer.addText(cluster);
        buffer.guessSegmentProperties();
        shape(this.font, buffer);
        return buffer.getGlyphInfos().some(({ codepoint }) => this.handle.glyphHasColorPaint(codepoint) || this.handle.getGlyphColorLayers(codepoint).length > 0 || this.font.getGlyphColorPng(codepoint) !== undefined || this.handle.glyphSvg(codepoint) !== undefined);
    }

    colorFormats() {
        return { layers: this.handle.hasColorLayers(), paint: this.handle.hasColorPaint(), png: this.handle.hasColorPng(), svg: this.handle.hasColorSvg() };
    }

    coordinates(settings?: Parameters<typeof CharacterStyle.of>[0]): Coordinates {
        const character = CharacterStyle.of(settings);
        const axes = this.#axes;
        const { WEIGHT, WIDTH, ITALIC, SLANT_ANGLE, OPTICAL_SIZE } = StyleTag;
        const slope = CharacterStyle.Slope.match(character.slope, {
            Normal: (): Coordinates => ({ [ITALIC]: 0, [SLANT_ANGLE]: 0 }),
            Italic: (): Coordinates => (Record.has(axes, ITALIC) ? { [ITALIC]: 1 } : { [SLANT_ANGLE]: -character.angle() }),
            Oblique: ({ angle }): Coordinates => (Record.has(axes, SLANT_ANGLE) ? { [ITALIC]: 0, [SLANT_ANGLE]: -angle } : { [ITALIC]: angle > 0 ? 1 : 0 }),
        });
        const sized: Coordinates = character.opticalSizing === 'auto' ? { [OPTICAL_SIZE]: character.size } : {};
        const requested: Coordinates = { [WEIGHT]: character.weight, [WIDTH]: character.width, ...slope, ...sized, ...character.variations };
        return Record.filterMap(requested, (value, tag) =>
            Record.get(axes, tag).pipe(
                Option.map(({ min, max }) => Number.clamp(value, { minimum: min, maximum: max })),
                Result.fromOption(Function.constVoid),
            ),
        );
    }

    at(settings?: Parameters<typeof CharacterStyle.of>[0], { bold = false, slant = 0 }: Partial<FontInstance['synthesis']> = {}) {
        const character = CharacterStyle.of(settings);
        return settings === undefined && !bold && slant === 0 ? this.#opened : this.#instance(character, settings === undefined ? {} : this.coordinates(character), { bold, slant });
    }

    #instance(character: CharacterStyle, overrides: Coordinates, synthesis: FontInstance['synthesis']) {
        const { bold, slant } = synthesis;
        const coordinates = Record.fromIterableWith(this.axes, ({ tag, value }) => [tag, overrides[tag] ?? value]);
        const font = new Font(this.handle);
        const strength = bold ? 1 / 24 : 0;
        font.setScale(this.scale, this.scale);
        font.setVariations(Record.collect(coordinates, (tag, value) => new Variation(tag, value)));
        font.setSyntheticBold(strength, strength, true);
        font.setSyntheticSlant(Math.tan((slant * Math.PI) / 180));
        return new FontInstance({ face: this, character, synthesis, coordinates, font, metrics: FontMetrics.of(font, (position) => position / this.scale, this.tables) });
    }

    instanceName(coordinates: Coordinates) {
        const coordinateOf = (axis: string) => coordinates[axis] ?? this.font.style(axis);
        return Array.findFirst(this.namedInstances, ({ variations }) => this.axes.every(({ tag }) => Option.exists(Record.get(variations, tag), (coordinate) => this.styles.same(coordinate, coordinateOf(tag))))).pipe(
            Option.flatMap(Struct.get('style')),
            Option.orElse(() => this.styles.name(coordinateOf)),
        );
    }

    fallback(local: FontFace, { language, text, size = 16 }: { readonly language: string; readonly text?: string; readonly size?: number }) {
        return Effect.gen({ self: this }, function* () {
            const subject = `${language} fallback of ${local.name()} for ${this.name()}`;
            const character = yield* Effect.mapError(CharacterStyle.makeEffect({ language: Option.some(language), size }), TypesettingError.from({ _tag: 'Unsupported' }, `language ${language}`));
            const listed = text === undefined ? [...((yield* CharacterSets.exemplars(language)).sets['main'] ?? [])] : [];
            const sample = text ?? listed.filter((cluster) => this.covers(cluster) && local.covers(cluster)).join('');
            const shaped = (face: FontFace, opticalSize: number) => face.at(CharacterStyle.make({ ...character, variations: { [StyleTag.OPTICAL_SIZE]: opticalSize } })).shape(sample);
            const web = shaped(this, size);
            const missing = Array.dedupe([...web.missing(), ...shaped(local, size).missing()]);
            yield* Array.isArrayNonEmpty(missing) ? TypesettingError.of({ _tag: 'Unmapped', characters: missing }, `sample of ${this.name()} in ${local.name()}`) : Effect.void;
            const settle = (ratio: number, ratios: ReadonlySet<number>): Option.Option<number> =>
                Number.divide(web.advance(), shaped(local, ratio * size).advance()).pipe(
                    Option.map((quotient) => Number.round(quotient, 2)),
                    Option.filter(Number.isGreaterThan(0)),
                    Option.flatMap((next) => (ratios.has(next) ? Option.some(next) : settle(next, new Set([...ratios, next])))),
                );
            const sizeAdjust = yield* Effect.fromOption(settle(1, new Set()), () => TypesettingError.of({ _tag: 'Unsupported' }, subject));
            const { ascender, descender, lineGap } = web.font.metrics.horizontal;
            const fallback = Schema.decodeUnknownEffect(FontFallback)({ local: Array.dedupe(Array.getSomes([local.fullName, local.postscriptName])), sizeAdjust, ascentOverride: ascender / sizeAdjust, descentOverride: -descender / sizeAdjust, lineGapOverride: lineGap / sizeAdjust });
            return yield* Effect.mapError(fallback, TypesettingError.from({ _tag: 'Unsupported' }, subject));
        }).pipe(Effect.withSpan('FontFace.fallback'));
    }

    slices() {
        const codePoints = Array.fromIterable(this.codePoints);
        const letters = codePoints.filter((codePoint) => LETTERS.contains(GeneralCategory.forChar(codePoint))).map((codePoint) => Script.forChar(codePoint));
        const codesOf = (script: Script) => Array.fromNullishOr(script.shortName());
        const owners = Array.fromIterable(new Set(letters).difference(SHARED)).flatMap((script) => codesOf(script).map((code) => ({ code, value: script.toIntegerValue() })));
        const owned = codePoints.flatMap((codePoint) => {
            const codes = owners.flatMap(({ value, code }) => (EXTENSIONS.hasScript(codePoint, value) ? [code] : []));
            return (codes.length > 0 ? codes : codesOf(Script.Common)).map((script) => ({ script, codePoint }));
        });
        return Record.collect(Array.groupBy(owned, Struct.get('script')), (script, rows) => {
            const points = Array.map(rows, Struct.get('codePoint'));
            const ranges = Array.groupWith(
                Array.map(points, (codePoint, position) => ({ codePoint, run: codePoint - position })),
                (left, right) => left.run === right.run,
            );
            const unicodeRange = ranges.map((run) => {
                const [first, last] = [Array.headNonEmpty(run), Array.lastNonEmpty(run)].map(({ codePoint }) => codePoint.toString(16).toUpperCase().padStart(4, '0'));
                return first === last ? `U+${first}` : `U+${first}-${last}`;
            });
            return { script, unicodeRange: unicodeRange.join(', '), codePoints: points };
        });
    }

    descriptors() {
        const { WEIGHT, WIDTH, SLANT_ANGLE } = StyleTag;
        const range = (tag: string, otherwise: number) => this.#axes[tag] ?? { min: otherwise, max: otherwise };
        const formatRange = ({ min, max }: { readonly min: number; readonly max: number }, unit: string) =>
            Array.dedupe([min, max])
                .map((value) => `${value}${unit}`)
                .join(' ');
        const { min, max } = range(SLANT_ANGLE, this.metrics.italicAngle);
        const slanted = min === 0 && max === 0 ? 'normal' : `oblique ${formatRange({ min: 0 - max, max: 0 - min }, 'deg')}`;
        return { 'font-weight': formatRange(range(WEIGHT, this.weight), ''), 'font-stretch': formatRange(range(WIDTH, this.width), '%'), 'font-style': this.italic > 0 ? 'italic' : slanted };
    }
}

// --- [VALUES] --------------------------------------------------------------------------

const EXTENSIONS = new ScriptWithExtensions().asBorrowed;
const LETTERS = GeneralCategoryGroup.letter();
const SHARED = new Set([Script.Common, Script.Inherited]);

const PRESENTATIONS: ReadonlyMap<number, Presentation> = new Map([
    [0xfe_0e, 'text'],
    [0xfe_0f, 'emoji'],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const CODE_POINTS = Function.memoize(({ handle }: FontFace): ReadonlySet<number> => new Set(handle.collectUnicodes()));

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontFace };
