import { Array, Effect, Number, Option, Record, Schema, Struct, UndefinedOr } from 'effect';
import { TypographyError } from '#/errors';
import { CharacterSets } from '#/font/character-sets';
import type { Face } from '#/font/face';
import { CharacterStyle } from '#/style/character';

// --- [MODELS] --------------------------------------------------------------------------

class FontFallback extends Schema.Class<FontFallback, { readonly brand: unique symbol }>('FontFallback')({
    local: Schema.NonEmptyArray(Schema.String),
    sizeAdjust: Schema.Finite.check(Schema.isGreaterThan(0)),
    ...Struct.Record(['ascentOverride', 'descentOverride', 'lineGapOverride'], Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))),
}) {
    static readonly of = Effect.fn('FontFallback.of')(function* (web: Face, local: Face, { language, text, size }: { readonly language: string; readonly text?: string; readonly size: number }) {
        const [{ ShapedText }, { Variations }, style] = yield* Effect.all(
            [Effect.promise(() => import('#/shaping/shaped-text')), Effect.promise(() => import('#/font/variations')), Effect.mapError(CharacterStyle.makeEffect({ language: Option.some(language), size }), TypographyError.from({ _tag: 'Unsupported' }, `language ${language}`))],
            { concurrency: 'unbounded' },
        );
        const sample = yield* UndefinedOr.match(text, {
            onDefined: Effect.succeed,
            onUndefined: () =>
                Effect.map(CharacterSets.exemplars(language), ({ sets }) =>
                    Record.get(sets, 'main')
                        .pipe(Option.getOrElse(Array.empty<string>), Array.fromIterable)
                        .filter((cluster) => web.covers(cluster) && local.covers(cluster))
                        .join(''),
                ),
        });
        const shape = (face: Face, opticalSize: number) => {
            const font = face.instance({ [Variations.registered.size]: opticalSize });
            const instance = { font, layout: face.layout, metrics: face.metrics.at(font) };
            return { ...instance, shaped: ShapedText.of(instance, ShapedText.Run.make({ text: sample }), style) };
        };
        const shaped = Record.map({ web, local }, (face) => shape(face, size));
        const webAdvance = shaped.web.shaped.advance();
        const settle = (ratio: number, held: ReadonlySet<number>): Option.Option<number> =>
            Number.divide(webAdvance, shape(local, ratio * size).shaped.advance()).pipe(
                Option.filter(Number.isGreaterThan(0)),
                Option.map((quotient) => Number.round(quotient, 2)),
                Option.filter(Number.isGreaterThan(0)),
                Option.flatMap((next) => (held.has(next) ? Option.some(next) : settle(next, held.union(new Set([next]))))),
            );
        const sizeAdjust = yield* Array.match(Array.dedupe([...shaped.web.shaped.missing, ...shaped.local.shaped.missing]), {
            onEmpty: () =>
                Option.liftPredicate(webAdvance, Number.isGreaterThan(0)).pipe(
                    Option.flatMap(() => settle(1, new Set())),
                    Effect.fromOption(() => TypographyError.of({ _tag: 'Unsupported' }, `${language} fallback of ${local.name()} for ${web.name()}`)),
                ),
            onNonEmpty: (missing) => TypographyError.of({ _tag: 'Unmapped', characters: missing }, `sample of ${web.name()} in ${local.name()}`),
        });
        const { ascender, descender, lineGap } = shaped.web.metrics.extents.horizontal;
        const fallback = Schema.decodeUnknownEffect(FontFallback)({ local: Array.dedupe(Array.getSomes([local.fullName, local.postscriptName])), sizeAdjust, ascentOverride: ascender / sizeAdjust, descentOverride: -descender / sizeAdjust, lineGapOverride: lineGap / sizeAdjust });
        return yield* Effect.mapError(fallback, TypographyError.from({ _tag: 'Unsupported' }, `${language} fallback of ${local.name()} for ${web.name()}`));
    });

    descriptors() {
        return Record.map({ 'size-adjust': this.sizeAdjust, 'ascent-override': this.ascentOverride, 'descent-override': this.descentOverride, 'line-gap-override': this.lineGapOverride }, (ratio) => `${ratio * (1 + 2 ** -22) * 100}%`);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontFallback };
