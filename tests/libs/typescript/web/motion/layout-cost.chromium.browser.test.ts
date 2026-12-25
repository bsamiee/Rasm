import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { countLayouts } from '@rasm/testing/web/count-layouts';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { MotionToken } from '@rasm/web-motion/token';
import { Transition } from '@rasm/web-motion/transition';
import { Array, Effect, Record } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import type { Case } from 'effect/ui/testing';
import { page, userEvent } from 'vitest/browser';
import { ArrangementCases } from '#/arrangement.cases';
import { DisclosureCases } from '#/disclosure.cases';
import { EmphasisCases } from '#/emphasis.cases';
import { LayoutTransitionCases } from '#/layout-transition.cases';
import { MarqueeCases } from '#/marquee.cases';
import { PresenceCases } from '#/presence.cases';
import { TextTransitionCases } from '#/text/transition.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const cases: readonly { readonly move: string; readonly state: Case.Case<Case.AnyComponent, never>; readonly press: string }[] = [
    { move: 'a panel that collapses', state: DisclosureCases.collapse, press: 'Structure' },
    { move: 'a row that collapses', state: PresenceCases.collapse, press: 'Close Reading room' },
    { move: 'a row that enters', state: PresenceCases.slide, press: 'Open a room' },
    { move: 'tiles that trade places', state: LayoutTransitionCases.reorder, press: 'Reverse' },
    { move: 'tiles on an arc', state: LayoutTransitionCases.arc, press: 'Reverse' },
    { move: 'a tile that grows by its clip', state: LayoutTransitionCases.clip, press: 'Grow the plan' },
    { move: 'an endless band', state: MarqueeCases.held, press: 'Start' },
    { move: 'a badge that swells', state: EmphasisCases.pulse, press: 'Count up' },
    { move: 'a tile that grows as a surface', state: LayoutTransitionCases.surface, press: 'Grow the plan' },
    { move: 'a tile that grows behind a soft edge', state: LayoutTransitionCases.feather, press: 'Grow the plan' },
    { move: 'text that changes', state: TextTransitionCases.wrapped, press: 'Next' },
    { move: 'a number that rolls', state: TextTransitionCases.price, press: 'Next' },
    { move: 'a wheel that turns to its next card', state: ArrangementCases.wheel, press: 'Next' },
];

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each(cases)(
    'lays out no frame of $move',
    Effect.fnUntraced(function* ({ state, press }) {
        yield* attachElement('style', { textContent: MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier('10 minutes', [0.4, 0, 0.6, 1])) }).toCss() });
        const container = yield* attachElement('main');
        yield* BrowserCase.mount(state, container);
        const moves = animationsOf(container);
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: press, exact: true })));
        yield* Effect.promise(() => expect.poll(() => container.getAnimations({ subtree: true }).length).toBeGreaterThan(0));
        const draw = (share: number) => Effect.map(moves.seek({ progress: share }), () => container.getBoundingClientRect());
        yield* draw(0);
        const resized = yield* countLayouts(
            Effect.sync(() => {
                container.style.setProperty('padding-block-start', '1px');
                container.getBoundingClientRect();
            }),
        );

        assert.isAbove(resized, 0);
        assert.strictEqual(
            yield* countLayouts(
                Effect.forEach(
                    Array.makeBy(10, (step) => (step + 1) / 11),
                    draw,
                ),
            ),
            0,
        );
    }),
);
