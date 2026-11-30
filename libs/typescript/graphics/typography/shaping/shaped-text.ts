import { Array, Effect, Equal, Function, Number, Option, Order, Record, Schema, SchemaGetter, SchemaIssue, Struct, Tuple, UndefinedOr } from 'effect';
import { Buffer, BufferFlag, ClusterLevel, Direction, Feature, GlyphClass, GlyphFlag, otTagToLanguage, otTagToScript, shape } from 'harfbuzzjs';
import type { Face } from '#/font/face';
import { Tag } from '#/font/tables';
import { Span } from '#/shaping/segmentation';
import { TextStyle } from '#/style/text';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNSTYLED = TextStyle.make({});
const BUFFER = new Buffer();

// --- [MODELS] --------------------------------------------------------------------------

const GlyphFlags = Schema.Literals(Struct.keys(Struct.omit(GlyphFlag, ['DEFINED'])));
const GlyphClasses = Schema.Literals(Struct.keys(GlyphClass));
const FeatureString = Schema.String.pipe(
    Schema.decodeTo(Schema.instanceOf(Feature), {
        decode: SchemaGetter.transformEffect((given: string, options) => Effect.fromOption(Option.fromUndefinedOr(Feature.fromString(given)), () => new SchemaIssue.InvalidValue({ message: `Invalid HarfBuzz feature ${given}` }, given, options))),
        encode: SchemaGetter.String(),
    }),
);
class ShapedText extends Schema.Class<ShapedText, { readonly brand: unique symbol }>('ShapedText')({
    text: Schema.String.annotate({ description: 'Run text in settings numbering system' }),
    glyphs: Schema.Array(
        Schema.Struct({
            glyph: Schema.Int.annotate({ description: 'Glyph ID' }),
            cluster: Schema.Int.annotate({ description: 'UTF-16 offset in text of first character glyph shows' }),
            ...Struct.Record(['xAdvance', 'yAdvance', 'xOffset', 'yOffset'], Schema.Finite),
            extents: Schema.OptionFromOptionalKey(Schema.Struct(Struct.Record(['xBearing', 'yBearing', 'width', 'height'], Schema.Finite)).annotate({ description: 'Bounds from glyph origin, y up, height negative' })),
            scale: Schema.Finite.annotate({ description: 'Horizontal outline scale, 1 unscaled' }),
            class: GlyphClasses.annotate({ description: 'GDEF glyph class' }),
            flags: Schema.Array(GlyphFlags).annotate({ description: 'HarfBuzz glyph flags, UNSAFE_TO_CONCAT and SAFE_TO_INSERT_TATWEEL with their PRODUCE run flag' }),
        }),
    ).annotate({ description: 'Visual order, positions in em, mark glyphs moved by the style mark offsets' }),
    missing: Schema.Array(Schema.String).annotate({ description: 'Characters with no glyph, default-ignorables excluded' }),
}) {
    static readonly Run = Schema.Struct({
        text: Schema.String.annotate({ description: 'Text in one script and direction, or context around item' }),
        item: Schema.OptionFromOptionalKey(Span.annotate({ description: 'UTF-16 range shaped, text around it giving context, whole text when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
        features: Schema.Array(FeatureString)
            .annotate({ description: 'HarfBuzz features (tag, -tag, tag=value, tag[start:end] in UTF-16 offsets) after settings features' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
        kerns: Schema.Array(
            Schema.Struct({
                index: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)).annotate({ description: 'UTF-16 offset of the kerned point, the character before it taking the kerning' }),
                length: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)).annotate({ description: 'Characters from index the baseline shift moves' }),
                kerning: Schema.Finite.annotate({ description: 'Em added on the trailing side of the character before index, in place of stated' }),
                stated: Schema.Finite.annotate({ description: 'Face kerning at index in the same em, removed where index lies in item, 0 keeping the face kerning' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))),
                baselineShift: Schema.Finite.annotate({ description: 'Em the characters from index rise, negative lowering' }),
            }),
        )
            .annotate({ description: 'Manual kerning rows, each applied where its characters fall in item' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
        language: Schema.OptionFromOptionalKey(Tag.annotate({ description: 'layout.languageSystems tag (SRB, TRK), script default when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
        script: Schema.OptionFromOptionalKey(Tag.annotate({ description: 'layout.languageSystems script (cyrl, arab), detected from text when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
        direction: TextStyle.fields.direction.annotate({ description: 'Character direction, shaping the run alone in it and overriding its bidi levels inside a line, script direction alone and levels in a line when absent' }),
        vertical: Schema.Boolean.annotate({ description: 'Top to bottom setting, vert and vrt2 applying' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)), Schema.withConstructorDefault(Effect.succeed(false))),
        clusterLevel: Schema.Literals(Struct.keys(Struct.omit(ClusterLevel, ['DEFAULT'])))
            .annotate({ description: 'HarfBuzz cluster level, MONOTONE_CHARACTERS when absent' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed('MONOTONE_CHARACTERS')), Schema.withConstructorDefault(Effect.succeed('MONOTONE_CHARACTERS' as const))),
        flags: Schema.UniqueArray(Schema.Literals(Struct.keys(Struct.omit(BufferFlag, ['DEFAULT', 'DEFINED']))))
            .annotate({ description: 'HarfBuzz buffer flags (BOT, EOT, PRODUCE_UNSAFE_TO_CONCAT), none when absent' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
    });
    static readonly enclosing = (boxes: readonly Record.ReadonlyRecord<'minX' | 'minY' | 'maxX' | 'maxY', number>[]) =>
        Option.map(Option.liftPredicate(boxes, Array.isReadonlyArrayNonEmpty), (enclosed) => enclosed.reduce((box, each) => ({ minX: Math.min(box.minX, each.minX), minY: Math.min(box.minY, each.minY), maxX: Math.max(box.maxX, each.maxX), maxY: Math.max(box.maxY, each.maxY) })));
    static readonly convert = (run: typeof ShapedText.Run.Type, settings: TextStyle) => {
        const offset = (at: number) => (at > run.text.length ? at : settings.digits(run.text.slice(0, at)).length);
        return {
            ...run,
            text: settings.digits(run.text),
            item: Option.map(run.item, ({ start, end }) => Span.make({ start: offset(start), end: offset(end) })),
            features: run.features.map(({ tag, value, start, end }) => new Feature(tag, value, offset(start), offset(end))),
            kerns: run.kerns.map(({ index, length, ...row }) => ({ ...row, index: offset(index), length: offset(index + length) - offset(index) })),
        };
    };
    static readonly of = ({ font, em }: Pick<Face, 'font' | 'em'>, run: typeof ShapedText.Run.Type, settings = UNSTYLED) => {
        const { text, kerns, direction, span, characters, infos, positions } = position({ font }, run, settings);
        const unmapped = new Set(infos.filter(({ codepoint }) => codepoint === 0).map(Struct.get('cluster')));
        const shaped = Array.zipWith(infos, positions, ({ codepoint, cluster, flags: glyphFlags }, placed) => ({
            glyph: codepoint,
            cluster,
            ...Record.map(placed, em),
            extents: Option.map(Option.fromUndefinedOr(font.glyphExtents(codepoint)), Record.map(em)),
            scale: 1,
            class: Option.getOrThrow(Option.map(Record.findFirst(GlyphClass, Equal.equals(font.face.getGlyphClass(codepoint))), Tuple.get(0))),
            flags: GlyphFlags.literals.filter((flag) => (glyphFlags & GlyphFlag[flag]) !== 0),
        }));
        const backward = Option.match(direction, { onNone: () => Option.exists(Option.all([Array.head(infos), Array.last(infos)]), ([first, last]) => first.cluster > last.cluster), onSome: (given) => given === 'RTL' });
        return ShapedText.make({
            text,
            glyphs: kern(offsetMarks(shaped, settings.marks), kerns, span, backward),
            missing: Array.dedupe(characters.filter(({ cluster }) => unmapped.has(cluster)).map(({ codepoint }) => String.fromCodePoint(codepoint))),
        });
    };
    static readonly kerning = (face: Pick<Face, 'font' | 'em'>, run: typeof ShapedText.Run.Type) => {
        const kerned = position(face, run, UNSTYLED);
        const unkerned = position(face, { ...run, features: [...run.features, new Feature('kern', 0)] }, UNSTYLED);
        const owners = Map.groupBy(kerned.infos.keys(), (at) => Array.getUnsafe(kerned.infos, at).cluster);
        const edges = (span: Span) =>
            Option.map(
                Option.liftPredicate(
                    Array.range(span.start, span.end - 1).flatMap((offset) => owners.get(offset) ?? []),
                    Array.isArrayNonEmpty,
                ),
                (held) => ({ first: Array.min(held, Order.Number), last: Array.max(held, Order.Number) }),
            );
        const shift = ({ positions }: typeof kerned, from: number, to: number) => Number.sumAll(positions.slice(from, to).map(Struct.get('xAdvance'))) + Array.getUnsafe(positions, to).xOffset - Array.getUnsafe(positions, from).xOffset;
        return (preceding: Span, following: Span) =>
            Option.match(Option.all([edges(preceding), edges(following)]), {
                onNone: () => 0,
                onSome: ([own, next]) => {
                    const [left, right] = own.first < next.first ? [own.last, next.first] : [next.last, own.first];
                    return face.em(shift(kerned, left, right) - shift(unkerned, left, right));
                },
            });
    };

    get advance() {
        return Math.hypot(Math.sumPrecise(this.glyphs.map(Struct.get('xAdvance'))), Math.sumPrecise(this.glyphs.map(Struct.get('yAdvance'))));
    }
    get extents() {
        const [, boxes] = Array.mapAccum(this.glyphs, { x: 0, y: 0 }, (pen, { xAdvance, yAdvance, xOffset, yOffset, extents }) => {
            const inked = Option.filter(extents, ({ width, height }) => width !== 0 || height !== 0);
            const box = Option.map(inked, ({ xBearing, yBearing, width, height }) => {
                const [left, top] = [pen.x + xOffset + xBearing, pen.y + yOffset + yBearing];
                return { minX: Math.min(left, left + width), minY: top + height, maxX: Math.max(left, left + width), maxY: top };
            });
            return [{ x: pen.x + xAdvance, y: pen.y + yAdvance }, box];
        });
        return ShapedText.enclosing(Array.getSomes(boxes));
    }

    box({ x, y }: { readonly x: number; readonly y: number }) {
        return Option.map(this.extents, ({ minX, minY, maxX, maxY }) => ({ minX: minX - x, minY: minY - y, maxX: maxX + x, maxY: maxY + y }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const position = ({ font }: Pick<Face, 'font'>, run: typeof ShapedText.Run.Type, settings: TextStyle) => {
    const converted = ShapedText.convert(run, settings);
    const { text, item, features, language, script, direction, vertical, clusterLevel, flags } = converted;
    const span = Option.getOrElse(item, () => Span.make({ start: 0, end: text.length }));
    BUFFER.reset();
    BUFFER.addText(text, span.start, span.length);
    BUFFER.setClusterLevel(ClusterLevel[clusterLevel]);
    BUFFER.setFlags(Number.sumAll(Array.map(flags, (flag) => BufferFlag[flag])));
    Option.match(language, { onNone: Function.constVoid, onSome: (tag) => BUFFER.setLanguage(otTagToLanguage(tag)) });
    Option.match(script, { onNone: Function.constVoid, onSome: (tag) => BUFFER.setScript(otTagToScript(tag)) });
    Option.match(vertical ? Option.some('TTB' as const) : direction, { onNone: Function.constVoid, onSome: (key) => BUFFER.setDirection(Direction[key]) });
    BUFFER.guessSegmentProperties();
    const characters = BUFFER.getGlyphInfos();
    shape(font, BUFFER, [...Record.collect(settings.features, (tag, value) => new Feature(tag, value)), ...features]);
    return { ...converted, span, characters, infos: BUFFER.getGlyphInfos(), positions: BUFFER.getGlyphPositions() };
};
const offsetMarks = (glyphs: ShapedText['glyphs'], marks: TextStyle['marks']): ShapedText['glyphs'] => {
    const bases = glyphs.filter((glyph) => glyph.class !== 'MARK').toSorted((left, right) => right.cluster - left.cluster);
    const center = ({ yOffset, extents }: Pick<ShapedText['glyphs'][number], 'yOffset' | 'extents'>) => Option.map(extents, ({ yBearing, height }) => yOffset + yBearing + height / 2);
    const below = (glyph: ShapedText['glyphs'][number]) => Option.exists(Option.all([center(glyph), Array.findFirst(bases, ({ cluster }) => cluster <= glyph.cluster).pipe(Option.flatMap(center))]), ([own, base]) => own < base);
    return glyphs.map((glyph) => (glyph.class === 'MARK' ? { ...glyph, xOffset: glyph.xOffset + marks.x, yOffset: glyph.yOffset + (below(glyph) ? -marks.y : marks.y) } : glyph));
};
const kern = (glyphs: ShapedText['glyphs'], kerns: (typeof ShapedText.Run.Type)['kerns'], item: Span, backward: boolean): ShapedText['glyphs'] =>
    Array.match(kerns, {
        onEmpty: () => glyphs,
        onNonEmpty: (rows) => {
            const placed = glyphs.map(({ cluster }, at) => ({ cluster, at }));
            const trailing = new Map(
                Array.window([...(backward ? placed.toReversed() : placed), { cluster: item.end, at: -1 }], 2)
                    .filter(([own, next]) => next.cluster > own.cluster)
                    .flatMap(([own, next]) => Array.range(own.cluster + 1, next.cluster).map((point) => [point, own.at] as const)),
            );
            const advances = new Map(Array.flatMapNullishOr(rows, ({ index, kerning, stated }) => UndefinedOr.map(trailing.get(index), (at) => [at, kerning - (item.contains(index) ? stated : 0)] as const)));
            const shifts = new Map(rows.flatMap(({ index, length, baselineShift }) => Array.range(index, index + length - 1).map((cluster) => [cluster, baselineShift] as const)));
            return glyphs.map((glyph, at) => {
                const advance = advances.get(at) ?? 0;
                return { ...glyph, xAdvance: glyph.xAdvance + advance, xOffset: glyph.xOffset + (backward ? advance : 0), yOffset: glyph.yOffset + (shifts.get(glyph.cluster) ?? 0) };
            });
        },
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShapedText };
