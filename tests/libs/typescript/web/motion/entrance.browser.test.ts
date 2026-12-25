import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Effect } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { vi } from 'vitest';
import { page } from 'vitest/browser';
import { EntranceCases } from '#/entrance.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof EntranceCases)[keyof typeof EntranceCases]) {
    yield* attachElement('style', { textContent: MotionScheme.default.toCss() });
    yield* BrowserCase.mount(state, yield* attachElement('main'));
    const frame = page.getByRole('region', { name: 'Frame' }).element();
    const waiting = () => ['First', 'Second', 'Third'].filter((name) => page.getByRole('img', { name }).element().matches('[data-starting-style]'));
    return {
        opacity: (name: string) => Number.parseFloat(getComputedStyle(page.getByRole('img', { name }).element()).opacity),
        waits: (names: readonly string[]) => Effect.promise(() => vi.waitUntil(() => waiting().join() === names.join())),
        reports: (text: string) => Effect.promise(() => vi.waitUntil(() => page.getByRole('status').element().textContent === text)),
        scroll: (top: number) => Effect.sync(() => frame.scrollTo({ top, behavior: 'instant' })),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'lets each card arrive once, as half of it comes into view, and hides nothing a reader saw first',
    Effect.fnUntraced(function* () {
        const { opacity, waits, reports, scroll } = yield* open(EntranceCases.once);
        yield* waits(['Second', 'Third']);
        assert.strictEqual(opacity('First'), 1);
        yield* scroll(160);
        yield* waits(['Second', 'Third']);
        yield* scroll(260);
        yield* waits(['Third']);
        yield* Effect.promise(() => expect.poll(() => opacity('Second')).toBe(1));
        yield* scroll(0);
        yield* waits(['Third']);

        yield* reports('out in');
    }),
);

it.effect(
    'lets a card arrive that has to be whole in view, although it waits below its place',
    Effect.fnUntraced(function* () {
        const { waits, scroll } = yield* open(EntranceCases.whole);
        yield* waits(['Second', 'Third']);
        yield* scroll(290);
        yield* waits(['Second', 'Third']);
        yield* scroll(300);

        yield* waits(['Third']);
    }),
);

it.effect(
    'takes a card back once it has left the view for good, where it repeats',
    Effect.fnUntraced(function* () {
        const { waits, reports, scroll } = yield* open(EntranceCases.repeated);
        yield* waits(['Second', 'Third']);
        yield* scroll(260);
        yield* waits(['First', 'Third']);
        yield* scroll(0);
        yield* waits(['Second', 'Third']);
        yield* scroll(260);
        yield* waits(['First', 'Third']);

        yield* reports('out in out in');
    }),
);
