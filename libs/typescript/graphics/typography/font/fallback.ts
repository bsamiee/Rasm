import { Array, Effect, Record, Result, Schema, Struct } from 'effect';
import { TypographyError } from '#/errors';
import type { Face } from '#/font/face';

// --- [MODELS] --------------------------------------------------------------------------

class FontFallback extends Schema.Class<FontFallback, { readonly brand: unique symbol }>('FontFallback')({
    local: Schema.NonEmptyArray(Schema.String),
    sizeAdjust: Schema.Finite.check(Schema.isGreaterThan(0)),
    ...Struct.Record(['ascentOverride', 'descentOverride', 'lineGapOverride'], Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))),
}) {
    static readonly of = Effect.fn('FontFallback.of')(function* (web: Face, local: Face, language: string) {
        const [{ ShapedText }, { ExemplarCharacters, Locale }] = yield* Effect.all([Effect.promise(() => import('#/shaping/shaped-text')), Effect.promise(() => import('icu'))], { concurrency: 'unbounded' });
        const exemplars = yield* Effect.try({ try: () => ExemplarCharacters.createMain(Locale.fromString(language)), catch: TypographyError.of({ _tag: 'Unsupported' }, `language ${language}`) });
        const sample = Iterator.from(web.font.face.collectUnicodes())
            .filter((point) => exemplars.contains(point))
            .map((point) => String.fromCodePoint(point))
            .filter((character) => local.covers(character))
            .toArray();
        return yield* Effect.fromResult(
            Result.gen(function* () {
                const text = yield* Array.match(sample, { onEmpty: () => Result.fail(TypographyError.unsupported(`${language} exemplar characters of ${web.name()} in ${local.name()}`)), onNonEmpty: (characters) => Result.succeed(characters.join('')) });
                const advance = Record.map({ web, local }, (face) => ShapedText.of(face, ShapedText.Run.make({ text })).advance());
                const names = yield* Array.match(Array.dedupe(Array.getSomes([local.fullName, local.postscriptName])), { onEmpty: () => Result.fail(TypographyError.unsupported(`local() name of ${local.name()}`)), onNonEmpty: Result.succeed });
                const sizeAdjust = advance.web / advance.local;
                const { ascender, descender, lineGap } = web.metrics.extents.horizontal;
                return yield* Result.fromOption(FontFallback.makeOption({ local: names, sizeAdjust, ascentOverride: ascender / sizeAdjust, descentOverride: -descender / sizeAdjust, lineGapOverride: lineGap / sizeAdjust }), () => TypographyError.unsupported(`fallback metrics of ${local.name()} for ${web.name()}`));
            }),
        );
    });

    descriptors() {
        return Record.map(Struct.renameKeys(Struct.pick(this, ['sizeAdjust', 'ascentOverride', 'descentOverride', 'lineGapOverride']), { sizeAdjust: 'size-adjust', ascentOverride: 'ascent-override', descentOverride: 'descent-override', lineGapOverride: 'line-gap-override' }), (ratio) => `${ratio * 100}%`);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontFallback };
