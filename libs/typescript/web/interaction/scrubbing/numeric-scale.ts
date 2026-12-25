import { Array, Number, Option, Order, Record, Schema, UndefinedOr } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const digitsOf = (value: number): { readonly significant: number; readonly decimals: number } => {
    const [mantissa = '', exponent = '0'] = Math.abs(value).toExponential().split('e');
    const digits = mantissa.replace('.', '').length;
    return { significant: digits, decimals: Number.max(0, digits - 1 - globalThis.Number(exponent)) };
};

const roundToStep = (base: number, count: number, step: number): number => {
    const digits = Number.max(digitsOf(base).decimals, digitsOf(count).decimals + digitsOf(step).decimals);
    return Number.round(base + count * step, Number.min(100, digits));
};

// --- [TYPES] ---------------------------------------------------------------------------

const positive = Schema.Finite.check(Schema.isGreaterThan(0));

class NumericScale extends Schema.Class<NumericScale, { readonly NumericScale: unique symbol }>('NumericScale')(
    Schema.Struct({ minimum: Schema.optionalKey(Schema.Finite), maximum: Schema.optionalKey(Schema.Finite), step: Schema.optionalKey(positive), stride: Schema.optionalKey(positive), detents: Schema.optionalKey(Schema.Struct({ values: Schema.Array(Schema.Finite), tolerance: Schema.Finite })) }).check(
        Schema.makeFilter(({ minimum = -Infinity, maximum = Infinity }) => minimum < maximum || 'minimum below maximum'),
        Schema.makeFilter(({ minimum, maximum, step, stride = step }) => stride !== undefined || (minimum !== undefined && maximum !== undefined) || 'step or stride on a scale open at one end'),
        Schema.makeFilter(({ step = 0, stride = step }) => stride >= step || 'stride no shorter than step'),
        Schema.makeFilter(({ minimum = -Infinity, maximum = Infinity, detents }) => detents === undefined || detents.values.every(Number.between({ minimum, maximum })) || 'detents between minimum and maximum'),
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
        return this.stride ?? this.step ?? (this.highest - this.lowest) / 100;
    }

    clamp(value: number): number {
        return Number.clamp(value, { minimum: this.lowest, maximum: this.highest });
    }

    canMove(value: number, direction: number): boolean {
        return this.clamp(value) !== (direction > 0 ? this.highest : this.lowest);
    }

    // --- [TICKS]

    #neighbors(value: number): { readonly below: number; readonly above: number } {
        const index = Number.round((value - (this.minimum ?? 0)) / (this.step ?? this.increment), 6);
        return { below: Math.floor(index), above: Math.ceil(index) };
    }

    #tick(index: number): number {
        const { minimum = 0, step = this.increment } = this;
        return this.clamp(roundToStep(minimum, index, step));
    }

    nearestTick(value: number, direction = 1): number {
        const target = this.clamp(value);
        const { below, above } = this.#neighbors(target);
        const low = this.#tick(below);
        const high = this.#tick(above);
        const risen = Number.round((target - low - (high - target)) / (this.step ?? this.increment), 6);
        const stop = risen > 0 || (risen === 0 && direction > 0) ? high : low;
        return this.step === undefined ? target : stop;
    }

    ticks(most: number): readonly number[] {
        const count = this.step === undefined || this.minimum === undefined || this.maximum === undefined ? 0 : this.#neighbors(this.maximum).above + 1;
        return count <= most ? Array.makeBy(count, (index) => this.#tick(index)).slice(0, count) : [];
    }

    // --- [ADJUSTMENT]

    snap(value: number, direction = 1): number {
        const target = this.clamp(value);
        const { values = [], tolerance = 0 } = this.detents ?? {};
        const matches = values.map((detent) => ({ detent, distance: Math.abs(detent - target) })).filter(({ distance }) => distance <= tolerance);
        return Array.match(matches, {
            onEmpty: () => this.nearestTick(target, direction),
            onNonEmpty: (near) =>
                Array.min(
                    near,
                    Order.mapInput(Number.Order, ({ distance }) => distance),
                ).detent,
        });
    }

    advance(value: number, steps: number): number {
        const from = this.clamp(value);
        const { below, above } = this.#neighbors(from);
        const advanced = this.clamp(roundToStep(from, steps, this.increment));
        const stops = steps * Math.round(this.increment / (this.step ?? this.increment));
        return this.step === undefined || !globalThis.Number.isInteger(steps) ? advanced : this.#tick((steps > 0 ? below : above) + stops);
    }

    drag(from: number, steps: number): number {
        const start = this.clamp(from);
        const reached = this.snap(start + steps * this.increment, steps);
        return steps > 0 ? Number.max(start, reached) : Number.min(start, reached);
    }

    restrict({ minimum = -Infinity, maximum = Infinity }: { readonly minimum?: number; readonly maximum?: number }): Option.Option<NumericScale> {
        const from = Number.max(minimum, this.lowest);
        const to = Number.min(maximum, this.highest);
        const open = this.step === undefined;
        const low = open || from === this.lowest ? from : this.#tick(this.#neighbors(from).above);
        const high = open || to === this.highest ? to : this.#tick(this.#neighbors(to).below);
        const { step, increment, detents } = this;
        const ends = Record.filter({ minimum: low, maximum: high }, globalThis.Number.isFinite);
        const remainingDetents = UndefinedOr.map(detents, ({ values, tolerance }) => ({ values: values.filter(Number.between({ minimum: low, maximum: high })), tolerance }));
        return low < high ? Option.some(NumericScale.make({ ...ends, stride: increment, ...(step !== undefined && { step }), ...(remainingDetents !== undefined && { detents: remainingDetents }) })) : Option.none();
    }

    // --- [CONVERSION]

    text(value: number, write: (value: number, options?: Intl.NumberFormatOptions) => string): string {
        const current = this.clamp(value);
        const text = write(current);
        const isTold = [-1, 1].map((steps) => this.advance(current, steps)).every((next) => next === current || write(next) !== text);
        return isTold ? text : write(current, { maximumSignificantDigits: digitsOf(current).significant });
    }

    fraction(value: number): Option.Option<number> {
        return Option.map(this.#limits, ({ minimum, maximum }) => (this.clamp(value) - minimum) / (maximum - minimum));
    }

    valueAt(fraction: number): Option.Option<number> {
        return Option.map(this.#limits, ({ minimum, maximum }) => this.snap(minimum + fraction * (maximum - minimum)));
    }

    get #limits() {
        return Option.all({ minimum: Option.fromUndefinedOr(this.minimum), maximum: Option.fromUndefinedOr(this.maximum) });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { NumericScale };
