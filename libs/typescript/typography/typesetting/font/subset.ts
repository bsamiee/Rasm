import { Array, Effect, Function, Match, Option, Record, Schema, String, Struct } from 'effect';
import { Buffer, shape } from 'harfbuzzjs';
import source subsetModule from 'harfbuzzjs/engine/harfbuzz-subset.wasm';
import { SubsetFlags, SubsetSets } from 'harfbuzzjs/engine/types';
import { Subsetter } from 'harfbuzzjs/subsetter';
import { createWoff2Codec, type Woff2Codec } from 'woff2-codec';
import { TypographyError } from '#/errors';
import { FontFace } from '#/font/face';

// --- [VALUES] --------------------------------------------------------------------------

const GLYPH_IDS = { renumber: SubsetFlags.DEFAULT, retain: SubsetFlags.RETAIN_GIDS } as const;
const SHAPED = { substitution: ['morx', 'mort'], positioning: ['kerx', 'kern'] } as const;
const CONTAINERS = { sfnt: (sfnt: Uint8Array) => sfnt, woff2: (sfnt: Uint8Array, codec: Woff2Codec): Uint8Array => codec.encode(sfnt).data } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePlan = Schema.decodeEffect(FontFace.SubsetPlan);
const FontSubset = Effect.gen(function* () {
    const subsetter = yield* Effect.tryPromise({ try: () => Subsetter.instantiate(subsetModule), catch: TypographyError.from({ _tag: 'Unsupported' }, 'HarfBuzz subsetter') });
    const codec = yield* Effect.acquireDisposable(Effect.tryPromise({ try: () => createWoff2Codec(), catch: TypographyError.from({ _tag: 'Unsupported' }, 'WOFF2 encoder') }));
    return Effect.fnUntraced(function* (face: FontFace, given: (typeof FontFace.SubsetPlan)['Encoded']) {
        const plan = yield* decodePlan(given);
        const subject = face.name();
        const tables = new Set(face.font.face.tableTags());
        const sfnt = yield* Effect.scoped(
            Effect.gen(function* () {
                const source = yield* Effect.acquireDisposable(Effect.sync(() => subsetter.createFace(face.sfnt.data, face.sfnt.index)));
                const input = yield* Effect.acquireDisposable(Effect.fromOption(Option.fromUndefinedOr(subsetter.createInput()), () => TypographyError.of({ _tag: 'Unsupported' }, subject)));
                const unicodes = input.set(SubsetSets.UNICODE);
                const glyphs = input.set(SubsetSets.GLYPH_INDEX);
                const features = input.set(SubsetSets.LAYOUT_FEATURE_TAG);
                const drops = input.set(SubsetSets.DROP_TABLE_TAG);
                const kept = Record.map(SHAPED, (tags) => tags.filter((tag) => tables.has(tag)));
                const passed = Record.values(kept).flat();
                Match.valueTags(plan.unicodes, {
                    All: () => unicodes.invert(),
                    Text: ({ text }) => {
                        const buffer = new Buffer();
                        buffer.addText(text);
                        buffer.guessSegmentProperties();
                        shape(face.font, buffer);
                        unicodes.add(Iterator.from(text).map((character) => character.codePointAt(0) ?? 0));
                        glyphs.add(buffer.getGlyphInfos().map(Struct.get('codepoint')));
                    },
                    Set: ({ codePoints }) => unicodes.add(codePoints),
                });
                yield* Array.isArrayNonEmpty(kept.substitution) && plan.unicodes._tag !== 'Text'
                    ? Effect.sync(() => {
                          glyphs.clear();
                          glyphs.invert();
                          drops.clear();
                          drops.add(['DSIG']);
                      })
                    : Effect.void;
                glyphs.add(plan.glyphs);
                Match.valueTags(plan.features, {
                    Default: ({ added }) => features.add(added),
                    Retain: () => {
                        features.clear();
                        features.invert();
                    },
                    Only: ({ tags }) => {
                        features.clear();
                        features.add(tags);
                    },
                });
                drops.delete(passed);
                input.setFlags(GLYPH_IDS[plan.glyphIds] | (Array.isArrayNonEmpty(passed) ? SubsetFlags.RETAIN_GIDS | SubsetFlags.PASSTHROUGH_UNRECOGNIZED : SubsetFlags.DEFAULT));
                yield* Effect.forEach(
                    Record.toEntries(plan.axes),
                    ([tag, axis]) =>
                        Effect.filterOrFail(
                            Effect.sync(() => Match.valueTags(axis, { Pinned: ({ value }) => input.pinAxisLocation(source, tag, value), Range: (range) => input.setAxisRange(source, tag, Option.getOrUndefined(range.min), Option.getOrUndefined(range.max), Option.getOrUndefined(range.default)) })),
                            Function.identity,
                            () => TypographyError.of({ _tag: 'Unsupported' }, `${String.trimEnd(tag)} axis of ${subject}`),
                        ),
                    { discard: true },
                );
                return yield* Effect.fromOption(Option.fromUndefinedOr(subsetter.subset(source, input)), () => TypographyError.of({ _tag: 'Unsupported' }, subject));
            }),
        );
        return yield* Effect.try({ try: () => CONTAINERS[plan.container](sfnt, codec), catch: TypographyError.from({ _tag: 'Unsupported' }, `${plan.container} encoding of ${subject}`) });
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontSubset };
