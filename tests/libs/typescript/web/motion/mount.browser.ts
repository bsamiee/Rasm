import '@rasm/web-motion/styles/motion.css';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Transition } from '@rasm/web-motion/transition';
import { Effect } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import type { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const slow = Transition.bezier('10 minutes', [0.4, 0, 0.6, 1]);

// --- [FIXTURES] ------------------------------------------------------------------------

const mount = (scheme: MotionScheme, styles = '') => {
    const textContent = scheme.toCss() + styles;
    return Effect.fnUntraced(function* (state: Case.Case<Case.AnyComponent, never>, policy?: string) {
        yield* attachElement('style', { textContent });
        const container = yield* attachElement('main');
        Object.assign(container.dataset, policy === undefined ? {} : { motion: policy });
        yield* BrowserCase.mount(state, container);
        return container;
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const motion = { mount, slow, standard: mount(MotionScheme.default), measured: mount(MotionScheme.of({ transition: slow })) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { motion };
