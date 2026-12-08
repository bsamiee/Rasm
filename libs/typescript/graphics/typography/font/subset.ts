import { Array, Context, Effect, Layer, Option, Predicate, Record, Schema, String, Struct } from 'effect';
import source subsetModule from 'harfbuzzjs/dist/harfbuzz-subset.wasm';
import { GeneralCategory, GeneralCategoryGroup, Script, ScriptWithExtensions } from 'icu';
import { woff2Encode } from 'woff-lib/woff2/encode';
import { TypographyError } from '#/errors';
import type { Face } from '#/font/face';
import { Tag } from '#/font/tag';

// --- [CONSTANTS] -----------------------------------------------------------------------

const [HB_MEMORY_MODE_WRITABLE, HB_SUBSET_SETS_LAYOUT_FEATURE_TAG, HB_SUBSET_FLAGS_DEFAULT, HB_SUBSET_FLAGS_RETAIN_GIDS] = [2, 6, 0x00_00, 0x00_02] as const;
const GLYPH_IDS = { renumber: HB_SUBSET_FLAGS_DEFAULT, retain: HB_SUBSET_FLAGS_RETAIN_GIDS } as const;
const CONTAINERS = {
    sfnt: (sfnt: Uint8Array) => Effect.succeed(sfnt),
    woff2: (sfnt: Uint8Array, subject: string) => Effect.try({ try: () => woff2Encode(sfnt), catch: TypographyError.of({ _tag: 'Unsupported' }, `WOFF2 encoding of ${subject}`) }),
} as const;
const EXTENSIONS = new ScriptWithExtensions().asBorrowed;
const LETTERS = GeneralCategoryGroup.letter();
const SHARED = new Set([Script.Common, Script.Inherited]);
const ASCII = new TextEncoder();

// --- [MODELS] --------------------------------------------------------------------------

class Exports extends Schema.Opaque<Exports>()(
    Schema.Struct({
        memory: Schema.instanceOf(WebAssembly.Memory),
        ...Struct.Record(
            [
                'initialize',
                'malloc',
                'free',
                'hb_blob_create',
                'hb_blob_destroy',
                'hb_blob_get_data',
                'hb_blob_get_length',
                'hb_face_create',
                'hb_face_destroy',
                'hb_face_reference_blob',
                'hb_set_add',
                'hb_set_clear',
                'hb_set_invert',
                'hb_subset_input_create_or_fail',
                'hb_subset_input_destroy',
                'hb_subset_input_unicode_set',
                'hb_subset_input_glyph_set',
                'hb_subset_input_set',
                'hb_subset_input_set_flags',
                'hb_subset_input_pin_axis_location',
                'hb_subset_input_set_axis_range',
                'hb_subset_or_fail',
            ],
            Schema.declare((input: unknown): input is (...parameters: readonly number[]) => number => Predicate.isFunction(input)),
        ),
    }).pipe(Schema.encodeKeys({ initialize: '_initialize' })),
) {}
const Codepoints = Schema.Array(Schema.Finite.check(Schema.isUint32())).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([])));
const Unicodes = Schema.TaggedUnion({ All: {}, Text: { text: Schema.String }, Set: { codePoints: Codepoints } });
const Axis = Schema.TaggedUnion({ Pinned: { value: Schema.Finite }, Range: Struct.Record(['min', 'default', 'max'], Schema.OptionFromOptionalKey(Schema.Finite)) });
const Features = Schema.TaggedUnion({ Default: { added: Schema.Array(Tag).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))) }, Retain: {}, Only: { tags: Schema.Array(Tag) } });
class Plan extends Schema.Opaque<Plan>()(
    Schema.Struct({
        unicodes: Unicodes,
        glyphs: Codepoints,
        glyphIds: Schema.Literals(Record.keys(GLYPH_IDS)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('renumber' as const)), Schema.withConstructorDefault(Effect.succeed('renumber' as const))),
        axes: Schema.Record(Tag, Axis).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
        features: Features.pipe(Schema.withDecodingDefaultKey(Effect.succeed(Features.cases.Default.make({}))), Schema.withConstructorDefault(Effect.succeed(Features.cases.Default.make({})))),
        container: Schema.Literals(Record.keys(CONTAINERS)),
    }),
) {}

// --- [SERVICES] ------------------------------------------------------------------------

class Subset extends Context.Service<Subset, Exports>()('@rasm/typography/font/subset') {
    static readonly Plan = Plan;
    static readonly layer = Layer.effect(
        this,
        Effect.promise(() => WebAssembly.instantiate(subsetModule)).pipe(
            Effect.flatMap(({ exports }) => Schema.decodeUnknownEffect(Exports)(exports)),
            Effect.tap((hb) => Effect.sync(() => hb.initialize())),
            Effect.orDie,
        ),
    );
    static readonly file = Effect.fn('Subset.file')(function* (face: Face, plan: Plan) {
        const hb = yield* Subset;
        const subject = face.name();
        const owned = (acquire: () => number, release: (pointer: number) => unknown) =>
            Effect.acquireRelease(
                Effect.filterOrFail(
                    Effect.sync(acquire),
                    (pointer) => pointer !== 0,
                    () => TypographyError.unsupported(subject),
                ),
                (pointer) => Effect.sync(() => release(pointer)),
            );
        const add = (set: number, values: Iterable<number>) => {
            Iterator.from(values).forEach((value) => {
                hb.hb_set_add(set, value);
            });
        };
        const { data, index } = face.sfnt;
        const sfnt = yield* Effect.scoped(
            Effect.gen(function* () {
                const bytes = yield* owned(() => hb.malloc(data.length), hb.free);
                new Uint8Array(hb.memory.buffer, bytes, data.length).set(data);
                const blob = yield* owned(() => hb.hb_blob_create(bytes, data.length, HB_MEMORY_MODE_WRITABLE, 0, 0), hb.hb_blob_destroy);
                const source = yield* owned(() => hb.hb_face_create(blob, index), hb.hb_face_destroy);
                const input = yield* owned(hb.hb_subset_input_create_or_fail, hb.hb_subset_input_destroy);
                const [unicodes, features] = [hb.hb_subset_input_unicode_set(input), hb.hb_subset_input_set(input, HB_SUBSET_SETS_LAYOUT_FEATURE_TAG)];
                Unicodes.match(plan.unicodes, {
                    All: () => hb.hb_set_invert(unicodes),
                    Text: ({ text }) =>
                        add(
                            unicodes,
                            Iterator.from(text).map((character) => character.codePointAt(0) ?? 0),
                        ),
                    Set: ({ codePoints }) => add(unicodes, codePoints),
                });
                add(hb.hb_subset_input_glyph_set(input), plan.glyphs);
                Features.match(plan.features, {
                    Default: ({ added }) => add(features, added.map(hbTag)),
                    Retain: () => {
                        hb.hb_set_clear(features);
                        hb.hb_set_invert(features);
                    },
                    Only: ({ tags }) => {
                        hb.hb_set_clear(features);
                        add(features, tags.map(hbTag));
                    },
                });
                hb.hb_subset_input_set_flags(input, GLYPH_IDS[plan.glyphIds]);
                yield* Effect.forEach(
                    Record.toEntries(plan.axes),
                    ([tag, axis]) =>
                        Effect.filterOrFail(
                            Effect.sync(() =>
                                Axis.match(axis, {
                                    Pinned: ({ value }) => hb.hb_subset_input_pin_axis_location(input, source, hbTag(tag), value),
                                    Range: (range) => hb.hb_subset_input_set_axis_range(input, source, hbTag(tag), ...[range.min, range.max, range.default].map(Option.getOrElse(() => Number.NaN))),
                                }),
                            ),
                            (placed) => placed !== 0,
                            () => TypographyError.unsupported(`${String.trimEnd(tag)} axis of ${subject}`),
                        ),
                    { discard: true },
                );
                const subset = yield* owned(() => hb.hb_subset_or_fail(source, input), hb.hb_face_destroy);
                const result = yield* owned(() => hb.hb_face_reference_blob(subset), hb.hb_blob_destroy);
                return new Uint8Array(hb.memory.buffer, hb.hb_blob_get_data(result, 0), hb.hb_blob_get_length(result)).slice();
            }),
        );
        return yield* CONTAINERS[plan.container](sfnt, subject);
    });
    static readonly slices = (face: Face) => {
        const codePoints = Array.fromIterable(face.codePoints);
        const owners = [...new Set(codePoints.filter((codePoint) => LETTERS.contains(GeneralCategory.forChar(codePoint))).map((codePoint) => Script.forChar(codePoint))).difference(SHARED)].flatMap((script) =>
            Option.fromNullishOr(script.shortName()).pipe(
                Option.map((code) => ({ code, value: script.toIntegerValue() })),
                Option.toArray,
            ),
        );
        const shared = Option.toArray(Option.fromNullishOr(Script.Common.shortName()));
        return Record.collect(
            Array.groupBy(
                codePoints.flatMap((codePoint) => {
                    const held = owners.filter(({ value }) => EXTENSIONS.hasScript(codePoint, value)).map(({ code }) => code);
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

const hbTag = (tag: string) => new DataView(ASCII.encode(tag).buffer).getUint32(0);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Subset };
