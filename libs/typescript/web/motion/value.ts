import { Schema } from 'effect';
import type { Transition } from '#/transition';

// --- [TYPES] ---------------------------------------------------------------------------

class MotionValue extends Schema.Class<MotionValue, { readonly brand: unique symbol }>('MotionValue')({ from: Schema.Finite, to: Schema.Finite, velocity: Schema.Finite, since: Schema.Finite }) {
    static readonly rest = (value: number): MotionValue => MotionValue.make({ from: value, to: value, velocity: 0, since: 0 });

    at(now: number, transition: Transition): ReturnType<ReturnType<Transition['between']>> {
        return transition.between(this.from, this.to, this.velocity)(Math.max(0, now - this.since));
    }

    toward(to: number, now: number, transition: Transition): MotionValue {
        const { value, velocity } = this.at(now, transition);
        return to === this.to ? this : MotionValue.make({ from: value, to, velocity, since: now });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { MotionValue };
