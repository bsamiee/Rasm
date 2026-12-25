import { Array, Number, Option, Order, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decimals = (value: number): number => {
    const [mantissa = '', exponent = '0'] = value.toExponential().split('e');
    return Number.max(0, (mantissa.split('.')[1]?.length ?? 0) - globalThis.Number(exponent));
};

const exact = (base: number, count: number, step: number): number => Number.round(base + count * step, Number.min(100, Number.max(decimals(base), decimals(count) + decimals(step))));

// --- [TYPES] ---------------------------------------------------------------------------

class NumericScale extends Schema.Class<NumericScale, { readonly NumericScale: unique symbol }>('NumericScale')(
    Schema.Struct({ minimum: Schema.optionalKey(Schema.Finite), maximum: Schema.optionalKey(Schema.Finite), step: Schema.Finite.check(Schema.isGreaterThan(0)).pipe(Schema.optionalKey), detents: Schema.optionalKey(Schema.Struct({ at: Schema.Array(Schema.Finite), within: Schema.Finite })) }).check(
        Schema.makeFilter(({ minimum = -Infinity, maximum = Infinity }) => minimum < maximum || 'minimum below maximum'),
        Schema.makeFilter(({ minimum, maximum, step }) => step !== undefined || (minimum !== undefined && maximum !== undefined) || 'step on a scale open at one end'),
        Schema.makeFilter(({ minimum = -Infinity, maximum = Infinity, detents }) => detents === undefined || detents.at.every(Number.between({ minimum, maximum })) || 'detents between minimum and maximum'),
    ),
) {
    // --- [LIMITS]

    get lowest(): number {
        return this.minimum ?? -Infinity;
    }

    get highest(): number {
        return this.maximum ?? Infinity;
    }

    get increment(): number {
        return this.step ?? (this.highest - this.lowest) / 100;
    }

    clamp(value: number): number {
        return Number.clamp(value, { minimum: this.lowest, maximum: this.highest });
    }

    canMove(value: number, direction: number): boolean {
        return this.clamp(value) !== (direction > 0 ? this.highest : this.lowest);
    }

    // --- [STOPS]

    #around(value: number): { readonly below: number; readonly above: number } {
        const index = Number.round((value - (this.minimum ?? 0)) / this.increment, 6);
        return { below: Math.floor(index), above: Math.ceil(index) };
    }

    #stop(index: number): number {
        const { minimum = 0, increment } = this;
        return this.clamp(exact(minimum, index, increment));
    }

    nearest(value: number, direction = 1): number {
        const target = this.clamp(value);
        const { below, above } = this.#around(target);
        const low = this.#stop(below);
        const high = this.#stop(above);
        const risen = Number.round((target - low - (high - target)) / this.increment, 6);
        const stop = risen > 0 || (risen === 0 && direction > 0) ? high : low;
        return this.step === undefined ? target : stop;
    }

    stops(most: number): readonly number[] {
        const count = this.step === undefined || this.minimum === undefined || this.maximum === undefined ? 0 : this.#around(this.maximum).above + 1;
        return count <= most ? Array.makeBy(count, (index) => this.#stop(index)).slice(0, count) : [];
    }

    // --- [ADJUSTMENT]

    snap(value: number, direction = 1): number {
        const target = this.clamp(value);
        const { at = [], within = 0 } = this.detents ?? {};
        const caught = at.map((detent) => ({ detent, apart: Math.abs(detent - target) })).filter(({ apart }) => apart <= within);
        return Array.match(caught, {
            onEmpty: () => this.nearest(target, direction),
            onNonEmpty: (near) =>
                Array.min(
                    near,
                    Order.mapInput(Number.Order, ({ apart }) => apart),
                ).detent,
        });
    }

    advance(value: number, steps: number): number {
        const from = this.clamp(value);
        const { below, above } = this.#around(from);
        const slid = this.clamp(exact(from, steps, this.increment));
        return this.step === undefined || !globalThis.Number.isInteger(steps) ? slid : this.#stop((steps > 0 ? below : above) + steps);
    }

    drag(from: number, steps: number): number {
        const start = this.clamp(from);
        const reached = this.snap(start + steps * this.increment, steps);
        return steps > 0 ? Number.max(start, reached) : Number.min(start, reached);
    }

    // --- [CONVERSION]

    fraction(value: number): Option.Option<number> {
        return Option.map(this.#limits, ({ minimum, maximum }) => (this.clamp(value) - minimum) / (maximum - minimum));
    }

    at(fraction: number): Option.Option<number> {
        return Option.map(this.#limits, ({ minimum, maximum }) => this.snap(minimum + fraction * (maximum - minimum)));
    }

    get #limits() {
        return Option.all({ minimum: Option.fromUndefinedOr(this.minimum), maximum: Option.fromUndefinedOr(this.maximum) });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { NumericScale };
