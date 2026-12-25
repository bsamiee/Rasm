import { Schema } from 'effect';
import { Transition } from '#/transition';

// --- [TYPES] ---------------------------------------------------------------------------

class MotionValue extends Schema.Class<MotionValue, { readonly brand: unique symbol }>('MotionValue')({ from: Schema.Finite, to: Schema.Finite, velocity: Schema.Finite, startTime: Schema.Finite, transition: Transition }) {
    static readonly rest = (value: number): MotionValue => MotionValue.make({ from: value, to: value, velocity: 0, startTime: 0, transition: Transition.instant });

    sample(time: number): ReturnType<ReturnType<Transition['between']>> {
        return this.transition.between(this.from, this.to, this.velocity)(Math.max(0, time - this.startTime));
    }

    retarget(to: number, now: number, transition: Transition, { response = 0 }: { readonly response?: number } = {}): MotionValue {
        const { value, velocity } = this.sample(now);
        return to === this.to ? this : MotionValue.make({ from: value, to, velocity: velocity + (to - this.to) * response * transition.decay, startTime: now, transition });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { MotionValue };
