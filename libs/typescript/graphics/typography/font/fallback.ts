import { Array, Record, Result, Schema, Struct } from 'effect';
import { TypographyError } from '#/errors';
import type { Face } from '#/font/face';
import { ShapedText } from '#/shaping/shaped-text';

// --- [MODELS] --------------------------------------------------------------------------

class FontFallback extends Schema.Class<FontFallback, { readonly brand: unique symbol }>('FontFallback')({
    local: Schema.NonEmptyArray(Schema.String),
    sizeAdjust: Schema.Finite.check(Schema.isGreaterThan(0)),
    ...Struct.Record(['ascentOverride', 'descentOverride', 'lineGapOverride'], Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))),
}) {
    static readonly of = (web: Face, local: Face, text: string) =>
        Result.gen(function* () {
            const advance = yield* Result.all(
                Record.map({ web, local }, (face) => {
                    const shaped = ShapedText.of(face, ShapedText.Run.make({ text }));
                    return Array.isReadonlyArrayEmpty(shaped.missing) && shaped.advance() > 0 ? Result.succeed(shaped.advance()) : Result.fail(TypographyError.unsupported(`${Array.match(shaped.missing, { onEmpty: () => 'zero-width text', onNonEmpty: Array.join(' ') })} in ${face.name()}`));
                }),
            );
            const names = yield* Array.match(Array.dedupe(Array.getSomes([local.fullName, local.postscriptName])), { onEmpty: () => Result.fail(TypographyError.unsupported(`local() name of ${local.name()}`)), onNonEmpty: Result.succeed });
            const sizeAdjust = advance.web / advance.local;
            const { ascender, descender, lineGap } = web.metrics.extents.horizontal;
            return yield* Result.fromOption(FontFallback.makeOption({ local: names, sizeAdjust, ascentOverride: ascender / sizeAdjust, descentOverride: -descender / sizeAdjust, lineGapOverride: lineGap / sizeAdjust }), () => TypographyError.unsupported(`negative line metrics of ${web.name()}`));
        });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontFallback };
