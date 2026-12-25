import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { Transition } from '@rasm/web-motion/transition';
import { Effect } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { curve: 'a spring that overshoots', transition: Transition.spring('300 millis', 0.4), velocity: 0 },
    { curve: 'a spring slower than critical', transition: Transition.spring('300 millis', -0.5), velocity: 0 },
    { curve: 'a spring already moving away', transition: Transition.spring('300 millis', 0.2), velocity: -8 },
    { curve: 'a spring stated by its physics', transition: Transition.make({ curve: { _tag: 'Physical', stiffness: 380, damping: 31.2, mass: 1 } }), velocity: 0 },
    { curve: 'a curve with a length of its own', transition: Transition.bezier('230 millis', [0.3, 0, 0.8, 0.15]), velocity: 0 },
])(
    'moves an element along the same path a script computes, with $curve',
    Effect.fnUntraced(function* ({ transition, velocity }) {
        const element = yield* attachElement('div');
        const { duration, easing } = transition.timing(velocity);
        const animation = element.animate({ translate: ['0px', '1000px'] }, { duration, easing, fill: 'both' });
        animation.pause();
        const path = transition.between(0, 1000, velocity * 1000);

        [0.02, 0.1, 0.25, 0.4, 0.6, 0.85, 1].forEach((share) => {
            animation.currentTime = share * duration;
            assert.approximately(Number.parseFloat(getComputedStyle(element).translate), path(share * duration).value, 12, `${share}`);
        });
    }),
);
