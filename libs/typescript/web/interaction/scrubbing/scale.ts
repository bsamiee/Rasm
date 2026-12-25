import { Array, Number, Option, Order, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class NumericScale extends Schema.Class<NumericScale, { readonly NumericScale: unique symbol }>('NumericScale')(
    Schema.Struct({ minimum: Schema.optionalKey(Schema.Finite), maximum: Schema.optionalKey(Schema.Finite), step: Schema.Finite.check(Schema.isGreaterThan(0)).pipe(Schema.optionalKey), detents: Schema.optionalKey(Schema.Struct({ at: Schema.Array(Schema.Finite), within: Schema.Finite })) }).check(
        Schema.makeFilter(({ minimum = -Infinity, maximum = Infinity }) => minimum < maximum || 'minimum below maximum'),
        Schema.makeFilter(({ minimum, maximum, step }) => step !== undefined || (minimum !== undefined && maximum !== undefined) || 'step on a scale open at one end'),
    ),
) {
    get #limits() {
        return { minimum: this.minimum ?? -Infinity, maximum: this.maximum ?? Infinity };
    }

    get #origin(): number {
        return this.minimum ?? 0;
    }

    get #decimals(): number {
        const places = (value: number) => value.toString().split('.')[1]?.length ?? 0;
        return Number.max(places(this.step ?? 0), places(this.#origin));
    }

    get increment(): number {
        return this.step ?? (this.#limits.maximum - this.#limits.minimum) / 100;
    }

    clamp(value: number): number {
        return Number.clamp(value, this.#limits);
    }

    snap(value: number): number {
        const { at = [], within = 0 } = this.detents ?? {};
        const stepped = this.step === undefined ? value : Number.round(this.#origin + Math.round((value - this.#origin) / this.step) * this.step, this.#decimals);
        const caught = at.map((detent) => ({ detent, apart: Math.abs(detent - value) })).filter(({ apart }) => apart <= within);
        return this.clamp(
            Array.match(caught, {
                onEmpty: () => stepped,
                onNonEmpty: (near) =>
                    Array.min(
                        near,
                        Order.mapInput(Number.Order, ({ apart }) => apart),
                    ).detent,
            }),
        );
    }

    advance(value: number, steps: number): number {
        const partial = Math.abs(steps) < 1;
        const grid = Number.round((value - this.#origin) / this.increment, 6);
        const aligned = steps > 0 ? Math.floor(grid) : Math.ceil(grid);
        const next = this.#origin + ((partial ? grid : aligned) + steps) * this.increment;
        return partial ? this.clamp(Number.round(next, this.#decimals + 2)) : this.snap(next);
    }

    fraction(value: number): Option.Option<number> {
        return Option.map(Option.all([Option.fromUndefinedOr(this.minimum), Option.fromUndefinedOr(this.maximum)]), ([minimum, maximum]) => (this.clamp(value) - minimum) / (maximum - minimum));
    }

    at(fraction: number): Option.Option<number> {
        return Option.map(Option.all([Option.fromUndefinedOr(this.minimum), Option.fromUndefinedOr(this.maximum)]), ([minimum, maximum]) => this.snap(minimum + fraction * (maximum - minimum)));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { NumericScale };
