import { Color } from '@rasm/color/color';
import { Array, Record, Result, Schema } from 'effect';
import { rgbaToThumbHash, thumbHashToApproximateAspectRatio, thumbHashToAverageRGBA, thumbHashToDataURL } from 'thumbhash';
import { MediaError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

class Placeholder extends Schema.Class<Placeholder, { readonly brand: unique symbol }>('Placeholder')({ hash: Schema.Uint8ArrayFromBase64 }) {
    // --- [ENCODING]

    static readonly encode = ({ width, height, data, colorSpace }: ImageData): Result.Result<Placeholder, MediaError> =>
        Result.gen(function* () {
            const { space } = yield* Result.fromOption(
                Array.findFirst(Record.values(Color.gamuts), (gamut) => gamut.space.cssId === colorSpace),
                MediaError.of({ _tag: 'Unsupported' }, colorSpace),
            );
            const maximum = 2 ** (8 * data.BYTES_PER_ELEMENT) - 1;
            const rgba =
                space === Color.gamuts.sRGB.space
                    ? data
                    : Array.chunksOf(data, 4).flatMap(([red, green = 0, blue = 0, alpha = 0]) => [
                          ...Color.of(space, [red / maximum, green / maximum, blue / maximum])
                              .toGamut({ space: Color.gamuts.sRGB.space })
                              .coords.map((channel) => (channel ?? 0) * maximum),
                          alpha,
                      ]);
            return Placeholder.make({ hash: yield* Result.try({ try: () => rgbaToThumbHash(width, height, rgba), catch: MediaError.of({ _tag: 'Unsupported' }, Placeholder.identifier) }) });
        });

    // --- [DECODING]

    dataUrl(): string {
        return thumbHashToDataURL(this.hash);
    }

    ratio(): number {
        return thumbHashToApproximateAspectRatio(this.hash);
    }

    average(): Color {
        const { r, g, b, a } = thumbHashToAverageRGBA(this.hash);
        return Color.of(Color.gamuts.sRGB.space, [r, g, b], a);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Placeholder };
