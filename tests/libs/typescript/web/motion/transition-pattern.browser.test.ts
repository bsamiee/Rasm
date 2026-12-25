import '@rasm/web-motion/styles/motion.css';
import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { MotionToken } from '@rasm/web-motion/token';
import { Transition } from '@rasm/web-motion/transition';
import { Effect, Record } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { expect, vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { TransitionPatternCases } from '#/transition-pattern.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const pictured = (picture: 'old' | 'new') => document.getAnimations().filter(({ effect }) => effect instanceof KeyframeEffect && effect.pseudoElement === `::view-transition-${picture}(page)`);

const written = (dir: string) =>
    Effect.acquireRelease(
        Effect.sync(() => {
            document.documentElement.dir = dir;
        }),
        () =>
            Effect.sync(() => {
                document.documentElement.removeAttribute('dir');
            }),
    );

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { travel: 'on', dir: 'ltr', button: 'On', side: 1 },
    { travel: 'back', dir: 'ltr', button: 'Back', side: -1 },
    { travel: 'on', dir: 'rtl', button: 'On', side: -1 },
    { travel: 'back', dir: 'rtl', button: 'Back', side: 1 },
])(
    'brings a page in from the side it lies on, going $travel in $dir text, and sends the other one away from it',
    Effect.fnUntraced(function* ({ dir, button, side }) {
        yield* written(dir);
        yield* attachElement('style', { textContent: MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier('10 minutes', [0.4, 0, 0.6, 1])) }).toCss() });
        yield* BrowserCase.mount(TransitionPatternCases.sharedAxis, yield* attachElement('main'));
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: button, exact: true })));
        yield* Effect.promise(() => vi.waitUntil(() => pictured('new').length > 0));
        const across = (picture: 'old' | 'new', progress: number) => {
            pictured(picture).forEach((animation) => {
                animation.pause();
                Object.assign(animation, { currentTime: Number(animation.effect?.getComputedTiming().endTime) * progress });
            });
            return Math.sign(Number.parseFloat(getComputedStyle(document.documentElement, `::view-transition-${picture}(page)`).translate) || 0) + 0;
        };
        const entering = [across('new', 0), across('new', 0.9999)];
        const leaving = [across('old', 0), across('old', 0.9999)];
        document.getAnimations().forEach((animation) => animation.finish());

        assert.deepStrictEqual({ entering: entering[0], leaving }, { entering: side, leaving: [0, -side] });
    }),
);

it.effect(
    'mixes a thumbnail with its picture around the middle of the way, and shows each alone at its end',
    Effect.fnUntraced(function* () {
        yield* attachElement('style', { textContent: MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier('10 minutes', [0.4, 0, 0.6, 1])) }).toCss() });
        yield* BrowserCase.mount(TransitionPatternCases.containerTransform, yield* attachElement('main'));
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'On', exact: true })));
        yield* Effect.promise(() => vi.waitUntil(() => pictured('new').length > 0));
        const mixed = [0.1, 0.5, 0.9].map((share) => {
            document.getAnimations().forEach((animation) => {
                animation.pause();
                Object.assign(animation, { currentTime: 600_000 * share });
            });
            return (['old', 'new'] as const).map((picture) => Number.parseFloat(getComputedStyle(document.documentElement, `::view-transition-${picture}(page)`).opacity));
        });
        document.getAnimations().forEach((animation) => animation.finish());

        assert.deepStrictEqual(mixed, [
            [1, 0],
            [0.5, 0.5],
            [0, 1],
        ]);
    }),
);

it.effect(
    'lets a press through to the page while one part of it still moves',
    Effect.fnUntraced(function* () {
        yield* attachElement('style', { textContent: MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier('10 minutes', [0.4, 0, 0.6, 1])) }).toCss() });
        yield* BrowserCase.mount(TransitionPatternCases.sharedAxis, yield* attachElement('main'));
        const on = page.getByRole('button', { name: 'On', exact: true });
        const { left, top, width, height } = page.getByRole('status').element().getBoundingClientRect();
        yield* Effect.promise(() => userEvent.click(on));
        yield* Effect.promise(() => vi.waitUntil(() => pictured('new').length > 0));
        const beneath = document.elementFromPoint(left + width / 2, top + height / 2)?.localName;
        yield* Effect.promise(() => userEvent.click(on, { timeout: 2000 }));
        yield* Effect.promise(() => expect.element(page.getByRole('status')).toHaveTextContent('Page 3'));
        document.getAnimations().forEach((animation) => animation.finish());

        assert.strictEqual(beneath, 'main');
    }),
);
