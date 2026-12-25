import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Effect } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const guestOf = (host: Element) => {
    const guest = document.createElement('div');
    guest.toggleAttribute('data-entrance', true);
    host.append(guest);
    return () => globalThis.Number(getComputedStyle(guest).getPropertyValue('--entrance'));
};

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { policy: 'system', first: 0 },
    { policy: 'reduced', first: 1 },
])(
    'brings an element in from $first under the policy $policy, and waits for a host that is still to be shown',
    Effect.fnUntraced(function* ({ policy, first }) {
        yield* attachElement('style', { textContent: MotionScheme.default.toCss() });
        const host = yield* attachElement('main');
        host.dataset['motion'] = policy;
        host.toggleAttribute('data-starting-style', true);
        const waiting = guestOf(host);
        assert.strictEqual(waiting(), 0);
        yield* Effect.sleep('100 millis');
        assert.strictEqual(waiting(), 0);
        host.toggleAttribute('data-starting-style', false);
        assert.strictEqual(waiting(), first);
        const late = guestOf(host);
        assert.strictEqual(late(), first);
        yield* Effect.promise(() => expect.poll(() => [waiting(), late()], { timeout: 5000 }).toStrictEqual([1, 1]));
    }, Effect.scoped),
);
