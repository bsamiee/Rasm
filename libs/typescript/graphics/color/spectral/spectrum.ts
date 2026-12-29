import { type Methods, spaces } from 'colorjs.io/fn';
import { interpolatorLinear } from 'culori/fn';
import { Array, Function, Record, Schema } from 'effect';
import jsColorEngine from 'jscolorengine';
import spectral from 'spectral.js';
import { Color } from '#/color';

// --- [TYPES] ---------------------------------------------------------------------------

class Spectrum extends Schema.Class<Spectrum, { readonly brand: unique symbol }>('Spectrum')({ start: Schema.Finite.check(Schema.isGreaterThan(0)), step: Schema.Finite.check(Schema.isGreaterThan(0)), values: Schema.NonEmptyArray(Schema.Finite) }) {
    static readonly #engine = new jsColorEngine.Spectral();

    static readonly #interpolator = Function.memoize(({ values }: Spectrum) => interpolatorLinear([...values, Array.lastNonEmpty(values)]));

    static readonly Illuminant = Schema.Literals(Spectrum.#engine.getIlluminants().map(({ name }) => name));

    static readonly Observer = Schema.Literals(Spectrum.#engine.getObservers().map(({ name }) => name));

    static readonly Viewing = Schema.Struct({ illuminant: Schema.optionalKey(Spectrum.Illuminant), observer: Schema.optionalKey(Spectrum.Observer), adaptationTransform: Schema.optionalKey(Color.AdaptationTransform) });

    static readonly fromColor = (color: Color): Spectrum =>
        Spectrum.make({
            start: 380,
            step: 10,
            values: new spectral.Color(
                color
                    .toGamut({ space: spaces.sRGB })
                    .components(spaces.sRGB)
                    .map((channel) => channel * 255),
            ).R,
        });

    resample({ start, step, count }: Pick<Spectrum, 'start' | 'step'> & { readonly count: number }): Spectrum {
        return start === this.start && step === this.step && count === this.values.length ? this : Spectrum.make({ start, step, values: Array.makeBy(count, (index) => Spectrum.#interpolator(this)(Color.clampUnit((start + index * step - this.start) / (this.step * this.values.length)))) });
    }

    color({ illuminant = 'D65', observer = '2', adaptationTransform }: { readonly [Key in keyof typeof Spectrum.Viewing.Type]?: (typeof Spectrum.Viewing.Type)[Key] | undefined } = {}): Color {
        const light = Spectrum.#engine.getIlluminant(illuminant);
        const eye = Spectrum.#engine.getObserver(observer);
        const first = Math.max(0, Math.ceil((Math.max(light.startnm, eye.startnm) - this.start) / this.step));
        const last = Math.min(this.values.length - 1, Math.floor((Math.min(light.endnm, eye.endnm) - this.start) / this.step));
        const tristimulus = (values: readonly number[]) => {
            const { X, Y, Z } = Spectrum.#engine.calculateXYZ(Spectrum.#engine.toSpectral(this.start + first * this.step, this.start + last * this.step, values.slice(first, last + 1), this.step), light, eye);
            return Color.fromPlain({ space: spaces.XYZ_D65, coords: [X, Y, Z], alpha: 1 });
        };
        return tristimulus(this.values).adapt(tristimulus(this.values.map(Function.constant(1))), Color.of(spaces.XYZ_D65, spaces.XYZ_D65.white), adaptationTransform);
    }

    metamerism(
        other: Spectrum,
        { reference, test, observer, method }: { readonly reference: typeof Spectrum.Illuminant.Type; readonly test: typeof Spectrum.Illuminant.Type; readonly observer?: typeof Spectrum.Observer.Type | undefined; readonly method?: Methods | undefined },
    ): { readonly reference: number; readonly test: number } {
        return Record.map({ reference, test }, (illuminant) => this.color({ illuminant, observer }).deltaE(other.color({ illuminant, observer }), method));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Spectrum };
