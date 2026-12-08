import { Array, Effect, Number, Option, Record, Schema, Struct } from 'effect';
import { TypographyError } from '#/errors';
import type { Face } from '#/font/face';
import { CharacterStyle } from '#/style/character';

// --- [MODELS] --------------------------------------------------------------------------

class FontFallback extends Schema.Class<FontFallback, { readonly brand: unique symbol }>('FontFallback')({
    local: Schema.NonEmptyArray(Schema.String),
    sizeAdjust: Schema.Finite.check(Schema.isGreaterThan(0)),
    ...Struct.Record(['ascentOverride', 'descentOverride', 'lineGapOverride'], Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))),
}) {
    static readonly of = Effect.fn('FontFallback.of')(function* (web: Face, local: Face, { language, text }: { readonly language: string; readonly text?: string }) {
        const unsupported = TypographyError.of({ _tag: 'Unsupported' }, `language ${language}`);
        const [{ ShapedText }, { ExemplarCharacters, Locale }, style] = yield* Effect.all([Effect.promise(() => import('#/shaping/shaped-text')), Effect.promise(() => import('icu')), Effect.mapError(CharacterStyle.makeEffect({ language: Option.some(language) }), unsupported)], { concurrency: 'unbounded' });
        const sample = yield* Option.match(Option.fromUndefinedOr(text), {
            onSome: Effect.succeed,
            onNone: () => Effect.try({ try: () => ExemplarCharacters.createMain(Locale.fromString(language)), catch: unsupported }).pipe(Effect.map((exemplars) => String.fromCodePoint(...web.codePoints.values().filter((point) => exemplars.contains(point) && local.covers(String.fromCodePoint(point)))))),
        });
        const shaped = Record.map({ web, local }, (face) => ShapedText.of(face, ShapedText.Run.make({ text: sample }), style));
        const sizeAdjust = yield* Array.match(Array.dedupe([...shaped.web.missing, ...shaped.local.missing]), { onEmpty: () => Effect.succeed(Number.round(shaped.web.advance() / shaped.local.advance(), 2)), onNonEmpty: (missing) => TypographyError.unmapped(`sample of ${web.name()} in ${local.name()}`, missing) });
        const { ascender, descender, lineGap } = web.metrics.extents.horizontal;
        const fallback = Schema.decodeUnknownEffect(FontFallback)({ local: Array.dedupe(Array.getSomes([local.fullName, local.postscriptName])), sizeAdjust, ascentOverride: ascender / sizeAdjust, descentOverride: -descender / sizeAdjust, lineGapOverride: lineGap / sizeAdjust });
        return yield* Effect.mapError(fallback, TypographyError.of({ _tag: 'Unsupported' }, `${language} fallback of ${local.name()} for ${web.name()}`));
    });

    descriptors() {
        return Record.map({ 'size-adjust': this.sizeAdjust, 'ascent-override': this.ascentOverride, 'descent-override': this.descentOverride, 'line-gap-override': this.lineGapOverride }, (ratio) => `${ratio * (1 + 2 ** -22) * 100}%`);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontFallback };
