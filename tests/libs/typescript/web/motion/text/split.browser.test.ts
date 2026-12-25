import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Effect } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { page } from 'vitest/browser';
import { SplitTextCases } from '#/text/split.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof SplitTextCases)[keyof typeof SplitTextCases]) {
    yield* attachElement('style', { textContent: MotionScheme.default.toCss() });
    const container = yield* attachElement('main');
    yield* BrowserCase.mount(state, container);
    return [...container.querySelectorAll<HTMLElement>('[part~="SplitText-unit"]')];
});

const starts = (units: readonly HTMLElement[]) => units.map((unit) => Number(unit.getAnimations()[0]?.effect?.getComputedTiming().delay));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'reads as one heading, and starts each word a stagger after the one before it',
    Effect.fnUntraced(function* () {
        const units = yield* open(SplitTextCases.word);

        yield* Effect.promise(() => expect.element(page.getByRole('heading', { name: 'A library on concrete plinths', exact: true })).toBeInTheDocument());
        assert.deepStrictEqual(starts(units), [0, 40, 80, 120, 160]);
    }),
);

it.effect.each([
    { text: 'accents and joined emoji', state: SplitTextCases.grapheme, units: ['C', 'a', 'f', 'é', '👩‍🔬'] },
    { text: 'letters that join, digits aside', state: SplitTextCases.joined, units: ['کتابخانه‌ی', 'ملی', '1', '2'] },
])(
    'keeps $text whole',
    Effect.fnUntraced(function* ({ state, units }) {
        const drawn = yield* open(state);

        assert.deepStrictEqual(
            drawn.map(({ textContent }) => textContent),
            units,
        );
    }),
);

it.effect(
    'starts the words of a line together, as the browser broke it',
    Effect.fnUntraced(function* () {
        const units = yield* open(SplitTextCases.line);
        const lines = () => units.map((unit) => unit.style.getPropertyValue('--stagger-index'));
        yield* Effect.promise(() => expect.poll(lines).toStrictEqual(['0', '0', '0', '1', '1', '2', '2', '2']));
        const heading = page.getByRole('heading').element();
        heading.style.setProperty('inline-size', '900px');

        yield* Effect.promise(() => expect.poll(() => new Set(lines()).size).toBe(1));
    }),
);
