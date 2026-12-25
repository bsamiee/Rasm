import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { MotionToken } from '@rasm/web-motion/token';
import { Transition } from '@rasm/web-motion/transition';
import { type Duration, Effect, Record } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { page, userEvent } from 'vitest/browser';
import { PresenceStyleCases } from '#/styles/presence.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { element: 'dialog', state: PresenceStyleCases.dialog, close: 'Close' },
    { element: 'popover', state: PresenceStyleCases.popover, close: 'Close' },
    { element: 'details', state: PresenceStyleCases.details, close: 'Open' },
])(
    'fades a $element of the browser out before it hides it',
    Effect.fnUntraced(function* ({ element, state, close }) {
        const theme = (duration: Duration.Input) => MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier(duration, [0.4, 0, 0.6, 1])) }).toCss();
        const sheet = yield* attachElement('style', { textContent: theme('100 millis') });
        const container = yield* attachElement('main');
        yield* BrowserCase.mount(state, container);
        const text = page.getByText('Glued laminated timber on concrete plinths').element();
        const box = text.parentElement ?? container;
        const opacity = () => Number.parseFloat(getComputedStyle(box, element === 'details' ? '::details-content' : undefined).opacity);
        const press = (name: string) => Effect.promise(() => userEvent.click(page.getByText(name, { exact: true })));
        yield* press('Open');
        yield* Effect.promise(() => expect.poll(opacity).toBe(1));
        sheet.textContent = theme('10 minutes');
        yield* press(close);

        assert.isTrue(text.checkVisibility());
        assert.approximately(opacity(), 1, 0.01);
        box.toggleAttribute('data-instant', true);
        container.getAnimations({ subtree: true }).forEach((animation) => animation.finish());
        yield* Effect.promise(() => expect.poll(() => text.checkVisibility() && element !== 'details').toBe(false));
    }),
);
