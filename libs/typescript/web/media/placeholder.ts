import { Schema } from 'effect';
import { thumbHashToApproximateAspectRatio, thumbHashToAverageRGBA, thumbHashToDataURL } from 'thumbhash';

// --- [MODELS] --------------------------------------------------------------------------

class Placeholder extends Schema.Class<Placeholder, { readonly brand: unique symbol }>('Placeholder')({ hash: Schema.Uint8ArrayFromBase64 }) {
    dataUrl(): string {
        return thumbHashToDataURL(this.hash);
    }

    ratio(): number {
        return thumbHashToApproximateAspectRatio(this.hash);
    }

    average(): string {
        const { r, g, b, a } = thumbHashToAverageRGBA(this.hash);
        return `color(srgb ${r} ${g} ${b} / ${a})`;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Placeholder };
