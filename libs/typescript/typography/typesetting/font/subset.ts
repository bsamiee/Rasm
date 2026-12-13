import { Array, Context, Effect, Function, Option, Record, Schema, String, Struct } from 'effect';
import { Buffer, shape } from 'harfbuzzjs';
import source subsetModule from 'harfbuzzjs/dist/harfbuzz-subset.wasm';
import { SubsetFlag, type SubsetSet, SubsetSets, Subsetter } from 'harfbuzzjs/subset';
import { GeneralCategory, GeneralCategoryGroup, Script, ScriptWithExtensions } from 'icu';
import { woff2Encode } from 'woff-lib/woff2/encode';
import { TypographyError } from '#/errors';
import type { Face } from '#/font/face';
import { Tag } from '#/font/tag';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GLYPH_IDS = { renumber: SubsetFlag.DEFAULT, retain: SubsetFlag.RETAIN_GIDS } as const;
const SHAPED = { substitution: ['morx', 'mort'], positioning: ['kerx', 'kern'] } as const;
const CONTAINERS = {
    sfnt: (sfnt: Uint8Array) => Effect.succeed(sfnt),
    woff2: (sfnt: Uint8Array, subject: string) => Effect.try({ try: () => woff2Encode(sfnt), catch: TypographyError.from({ _tag: 'Unsupported' }, `WOFF2 encoding of ${subject}`) }),
} as const;
const EXTENSIONS = new ScriptWithExtensions().asBorrowed;
const LETTERS = GeneralCategoryGroup.letter();
const SHARED = new Set([Script.Common, Script.Inherited]);

// --- [MODELS] --------------------------------------------------------------------------

const Codepoints = Schema.Array(Schema.Finite.check(Schema.isUint32())).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([])));
const Unicodes = Schema.TaggedUnion({ All: {}, Text: { text: Schema.String }, Set: { codePoints: Codepoints } });
const Axis = Schema.TaggedUnion({ Pinned: { value: Schema.Finite }, Range: Struct.Record(['min', 'default', 'max'], Schema.OptionFromOptionalKey(Schema.Finite)) });
const Features = Schema.TaggedUnion({ Default: { added: Schema.Array(Tag).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))) }, Retain: {}, Only: { tags: Schema.Array(Tag) } });

// --- [SERVICES] ------------------------------------------------------------------------

class Subset extends Context.Service<Subset>()('@rasm/typography/font/subset', {
    make: Effect.tryPromise({ try: () => Subsetter.instantiate(subsetModule), catch: TypographyError.from({ _tag: 'Unsupported' }, 'HarfBuzz subsetter') }),
}) {
    static readonly Plan = Schema.Struct({
        unicodes: Unicodes,
        glyphs: Codepoints,
        glyphIds: Schema.Literals(Record.keys(GLYPH_IDS)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('renumber' as const)), Schema.withConstructorDefault(Effect.succeed('renumber' as const))),
        axes: Schema.Record(Tag, Axis).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
        features: Features.pipe(Schema.withDecodingDefaultKey(Effect.succeed(Features.cases.Default.make({}))), Schema.withConstructorDefault(Effect.succeed(Features.cases.Default.make({})))),
        container: Schema.Literals(Record.keys(CONTAINERS)),
    });
    static readonly file = Effect.fn('Subset.file')(function* (face: Face, plan: typeof Subset.Plan.Type) {
        const hb = yield* Subset;
        const subject = face.name();
        const tables = new Set(face.font.face.tableTags());
        const sfnt = yield* Effect.scoped(
            Effect.gen(function* () {
                const source = yield* owned(Effect.sync(() => hb.createFace(face.sfnt.data, face.sfnt.index)));
                const input = yield* owned(Effect.fromOption(Option.fromUndefinedOr(hb.createInput()), () => TypographyError.of({ _tag: 'Unsupported' }, subject)));
                const unicodes = input.set(SubsetSets.UNICODE);
                const glyphs = input.set(SubsetSets.GLYPH_INDEX);
                const features = input.set(SubsetSets.LAYOUT_FEATURE_TAG);
                const drops = input.set(SubsetSets.DROP_TABLE_TAG);
                const kept = Record.map(SHAPED, (tags) => tags.filter((tag) => tables.has(tag)));
                const passed = Record.values(kept).flat();
                const whole = () => {
                    if (kept.substitution.length > 0) {
                        glyphs.clear();
                        glyphs.invert();
                        drops.clear();
                        drops.add('DSIG');
                    }
                };
                Unicodes.match(plan.unicodes, {
                    All: () => {
                        unicodes.invert();
                        whole();
                    },
                    Text: ({ text }) => {
                        const buffer = new Buffer();
                        buffer.addText(text);
                        buffer.guessSegmentProperties();
                        shape(face.font, buffer);
                        add(
                            unicodes,
                            Iterator.from(text).map((character) => character.codePointAt(0) ?? 0),
                        );
                        add(glyphs, buffer.getGlyphInfos().map(Struct.get('codepoint')));
                    },
                    Set: ({ codePoints }) => {
                        add(unicodes, codePoints);
                        whole();
                    },
                });
                add(glyphs, plan.glyphs);
                Features.match(plan.features, {
                    Default: ({ added }) => add(features, added),
                    Retain: () => {
                        features.clear();
                        features.invert();
                    },
                    Only: ({ tags }) => {
                        features.clear();
                        add(features, tags);
                    },
                });
                add(drops, passed, 'delete');
                input.setFlags(GLYPH_IDS[plan.glyphIds] | (Array.isArrayNonEmpty(passed) ? SubsetFlag.RETAIN_GIDS | SubsetFlag.PASSTHROUGH_UNRECOGNIZED : SubsetFlag.DEFAULT));
                yield* Effect.forEach(
                    Record.toEntries(plan.axes),
                    ([tag, axis]) =>
                        Effect.filterOrFail(
                            Effect.sync(() =>
                                Axis.match(axis, {
                                    Pinned: ({ value }) => input.pinAxisLocation(source, tag, value),
                                    Range: (range) => input.setAxisRange(source, tag, Option.getOrUndefined(range.min), Option.getOrUndefined(range.max), Option.getOrUndefined(range.default)),
                                }),
                            ),
                            Function.identity,
                            () => TypographyError.of({ _tag: 'Unsupported' }, `${String.trimEnd(tag)} axis of ${subject}`),
                        ),
                    { discard: true },
                );
                return yield* Effect.fromOption(Option.fromUndefinedOr(hb.subset(source, input)), () => TypographyError.of({ _tag: 'Unsupported' }, subject));
            }),
        );
        return yield* CONTAINERS[plan.container](sfnt, subject);
    });
    static readonly slices = (face: Face) => {
        const codePoints = Array.fromIterable(face.codePoints);
        const owners = [
            ...new Set(
                codePoints
                    .values()
                    .filter((codePoint) => LETTERS.contains(GeneralCategory.forChar(codePoint)))
                    .map((codePoint) => Script.forChar(codePoint)),
            ).difference(SHARED),
        ].flatMap((script) =>
            Option.fromNullishOr(script.shortName()).pipe(
                Option.map((code) => ({ code, value: script.toIntegerValue() })),
                Option.toArray,
            ),
        );
        const shared = Option.toArray(Option.fromNullishOr(Script.Common.shortName()));
        return Record.collect(
            Array.groupBy(
                codePoints.flatMap((codePoint) => {
                    const held = owners.flatMap(({ value, code }) => (EXTENSIONS.hasScript(codePoint, value) ? [code] : []));
                    return (Array.isArrayNonEmpty(held) ? held : shared).map((script) => ({ script, codePoint }));
                }),
                Struct.get('script'),
            ),
            (script, held) => {
                const points = Array.map(held, Struct.get('codePoint'));
                return {
                    script,
                    unicodeRange: Array.groupWith(
                        Array.map(points, (codePoint, position) => ({ codePoint, run: codePoint - position })),
                        (left, right) => left.run === right.run,
                    )
                        .map((run) => [Array.headNonEmpty(run).codePoint, Array.lastNonEmpty(run).codePoint].map((point) => point.toString(16).toUpperCase().padStart(4, '0')))
                        .map(([first, last]) => (first === last ? `U+${first}` : `U+${first}-${last}`))
                        .join(', '),
                    codePoints: points,
                };
            },
        );
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const owned = <A extends { readonly destroy: () => void }>(acquire: Effect.Effect<A, TypographyError>) => Effect.acquireRelease(acquire, (held) => Effect.sync(held.destroy));
const add = (set: SubsetSet, values: Iterable<number | string>, change: 'add' | 'delete' = 'add') => {
    Iterator.from(values).forEach((value) => {
        set[change](value);
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Subset };
