import { Color, mix } from 'spectral.js';

// --- [MODELS] --------------------------------------------------------------------------

class Pigment extends Color {
    static readonly mix = (...stops: readonly (readonly [Pigment, number])[]): Pigment => new Pigment(mix(...stops).R);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pigment };
