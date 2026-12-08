import { Color } from '@rasm/color/color';
import { Raster } from '@rasm/color/image/raster';
import { Result } from 'effect';
import { rgbaToThumbHash } from 'thumbhash';
import { Placeholder } from '#/asset/placeholder';
import { MediaError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodePlaceholder = (image: ImageData): Result.Result<Placeholder, MediaError> =>
    Result.gen(function* () {
        const raster = yield* Result.mapError(Raster.fromImageData(image), (cause) => MediaError.of({ _tag: 'Unsupported' }, cause.subject)(cause));
        const { width, height, data } = raster.to(Color.gamuts.sRGB.space);
        const ratio = Raster.scale(Uint8ClampedArray.of()) / Raster.scale(data);
        const rgba = Uint8ClampedArray.from(data, (sample) => sample * ratio);
        return Placeholder.make({ hash: yield* Result.try({ try: () => rgbaToThumbHash(width, height, rgba), catch: MediaError.of({ _tag: 'Unsupported' }, Placeholder.identifier) }) });
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { encodePlaceholder };
