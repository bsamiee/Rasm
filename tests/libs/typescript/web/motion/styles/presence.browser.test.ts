import '@rasm/web-motion/styles/motion.css';
import { assert, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { MotionToken } from '@rasm/web-motion/token';
import { Transition } from '@rasm/web-motion/transition';
import { Effect, Record } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { PresenceStyleCases } from '#/styles/presence.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const place = (node: Element) => getComputedStyle(node).translate;

const thrown = Effect.fnUntraced(function* (policy: string) {
    yield* attachElement('style', { textContent: MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier('10 minutes', [0.4, 0, 0.6, 1])) }).toCss() });
    const node = yield* attachElement('div', { textContent: 'Saved' });
    node.dataset['motion'] = policy;
    node.dataset['presence'] = '';
    node.style.cssText = '--enter-y: 16px; --exit-x: 24px; --exit-y: 0px; --rest-x: 90px; --rest-y: -8px';
    return node;
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { element: 'dialog', state: PresenceStyleCases.dialog },
    { element: 'popover', state: PresenceStyleCases.popover },
])(
    'fades a $element of the browser in as it opens, from beside its place',
    Effect.fnUntraced(function* ({ state }) {
        yield* attachElement('style', { textContent: MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier('10 minutes', [0.4, 0, 0.6, 1])) }).toCss() });
        const container = yield* attachElement('main');
        yield* BrowserCase.mount(state, container);
        const box = page.getByText('Glued laminated timber on concrete plinths').element().parentElement ?? container;
        const moves = animationsOf(container);
        yield* Effect.promise(() => userEvent.click(page.getByText('Open', { exact: true })));
        yield* Effect.promise(() => vi.waitUntil(() => box.getAnimations().length > 0));
        yield* moves.seek({ progress: 0 });
        const { opacity, translate } = getComputedStyle(box);
        yield* moves.finish;

        assert.deepStrictEqual([opacity, translate], ['0', '0px 16px']);
        assert.strictEqual(getComputedStyle(box).opacity, '1');
    }),
);

it.effect.each([
    { policy: 'system', leaving: '114px -8px' },
    { policy: 'reduced', leaving: '90px -8px' },
])(
    'lets an element go from the place it was moved to, where motion is $policy',
    Effect.fnUntraced(function* ({ policy, leaving }) {
        const node = yield* thrown(policy);
        node.dataset['rest'] = '';
        const held = place(node);
        node.toggleAttribute('data-ending-style', true);
        yield* animationsOf(node).finish;

        assert.deepStrictEqual([held, place(node)], ['90px -8px', leaving]);
    }),
);

it.effect.each([
    { holder: 'an element that enters', enters: true, leaving: '0px' },
    { holder: 'a plain element', enters: false, leaving: '114px -8px' },
])(
    'moves what enters inside $holder to $leaving',
    Effect.fnUntraced(function* ({ enters, leaving }) {
        const node = yield* thrown('system');
        node.toggleAttribute('data-presence', enters);
        const content = document.createElement('p');
        content.dataset['presence'] = '';
        content.dataset['endingStyle'] = '';
        node.append(content);
        yield* animationsOf(node).finish;

        assert.strictEqual(place(content), leaving);
    }),
);
