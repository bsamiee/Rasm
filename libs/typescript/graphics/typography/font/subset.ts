import { Array, Context, Effect, Layer, Option, Predicate, Record, Schema, String, Struct } from 'effect';
import source subsetModule from 'harfbuzzjs/dist/harfbuzz-subset.wasm';
import { Script, ScriptWithExtensions } from 'icu';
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
                'hb_subset_input_get_flags',
                'hb_subset_input_set_flags',
                'hb_subset_input_pin_axis_location',
                'hb_subset_input_set_axis_range',
                'hb_subset_or_fail',
            ],
            Schema.declare((input: unknown): input is (...parameters: readonly number[]) => number => Predicate.isFunction(input)),
        ),
    }).pipe(Schema.encodeKeys({ initialize: '_initialize' })),
) {}
const Unicodes = Schema.TaggedUnion({ All: {}, Text: { text: Schema.String }, Set: { codePoints: Schema.Array(Schema.Natural) } });
const Axis = Schema.TaggedUnion({ Pinned: { value: Schema.Finite }, Range: Struct.Record(['min', 'default', 'max'], Schema.OptionFromOptionalKey(Schema.Finite)) });
const Features = Schema.TaggedUnion({ Default: {}, Retain: {}, Only: { tags: Schema.Array(Tag) } });
class Plan extends Schema.Opaque<Plan>()(
    Schema.Struct({
        unicodes: Unicodes,
        glyphs: Schema.Array(Schema.Natural).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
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
        const fill = (set: number, values: Option.Option<Iterable<number>>) => {
            hb.hb_set_clear(set);
            Option.match(values, {
                onNone: () => {
                    hb.hb_set_invert(set);
                },
                onSome: (each) => {
                    Iterator.from(each).forEach((value) => {
                        hb.hb_set_add(set, value);
                    });
                },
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
                fill(
                    hb.hb_subset_input_unicode_set(input),
                    Unicodes.match(plan.unicodes, {
                        All: () => Option.none(),
                        Text: ({ text }) => Option.some(Iterator.from(text).map((character) => character.codePointAt(0) ?? 0)),
                        Set: ({ codePoints }) => Option.some(codePoints),
                    }),
                );
                fill(hb.hb_subset_input_glyph_set(input), Option.some(plan.glyphs));
                Features.match(plan.features, {
                    Default: () => undefined,
                    Retain: () => fill(hb.hb_subset_input_set(input, HB_SUBSET_SETS_LAYOUT_FEATURE_TAG), Option.none()),
                    Only: ({ tags }) => fill(hb.hb_subset_input_set(input, HB_SUBSET_SETS_LAYOUT_FEATURE_TAG), Option.some(tags.map(hbTag))),
                });
                hb.hb_subset_input_set_flags(input, hb.hb_subset_input_get_flags(input) | GLYPH_IDS[plan.glyphIds]);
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
        const codePoints = Array.fromIterable(face.font.face.collectUnicodes());
        const owners = [...new Set(codePoints.map((codePoint) => Script.forChar(codePoint))).difference(SHARED)].flatMap((script) =>
            Option.fromNullishOr(script.shortName()).pipe(
                Option.map((code) => ({ code, extensions: EXTENSIONS.getScriptExtensionsSet(script.toIntegerValue()) })),
                Option.toArray,
            ),
        );
        const shared = Option.toArray(Option.fromNullishOr(Script.Common.shortName()));
        return Record.collect(
            Array.groupBy(
                codePoints.flatMap((codePoint) => {
                    const held = owners.filter(({ extensions }) => extensions.contains(codePoint)).map(({ code }) => code);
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
