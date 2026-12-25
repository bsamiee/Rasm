import { it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { ScrollSpyCases } from '#/scroll/spy.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { state: 'block', to: [{ top: 281 }], reads: 'plan at rest section' },
    { state: 'block', to: [{ top: 270 }], reads: 'plan at rest' },
    { state: 'block', to: [{ top: 5000 }], reads: 'plan at rest notes' },
    { state: 'requested', to: [{ top: 5000 }], reads: 'plan at rest detail' },
    { state: 'mirrored', to: [{ left: -300 }], reads: 'plan at rest section' },
    { state: 'introduced', to: [{ top: 300 }, { top: 0 }], reads: 'nothing at rest plan nothing' },
    { state: 'wide', to: [{ top: 281 }], reads: 'plan at rest section' },
] as const)('reads "$reads" in $state after scrolls to $to', ({ state, to, reads }) =>
    Effect.gen(function* () {
        const opened = yield* openCase(ScrollSpyCases[state]);
        yield* opened.expectStatus('Reports', / at rest$/v);
        const scroller = page.getByTestId('scroller').element();
        yield* Effect.callback<void>((resume) => {
            const scrollThrough = ([place, ...rest]: readonly ScrollToOptions[]) => {
                scroller.addEventListener('scrollend', () => (rest.length === 0 ? resume(Effect.void) : scrollThrough(rest)), { once: true });
                scroller.scrollTo({ ...place, behavior: 'instant' });
            };
            scrollThrough(to);
        });
        yield* opened.expectStatus('Reports', reads);
    }),
);

it.live(
    'prefers the item the address names among those the end of the page shows',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ScrollSpyCases.block);
        yield* expectStatus('Reports', 'plan at rest');
        yield* Effect.acquireRelease(
            Effect.sync(() => location.assign('#detail')),
            () => Effect.sync(() => location.assign('#')),
        );
        yield* expectStatus('Reports', 'plan at rest detail');
    }),
);

it.live(
    'rests on the first of a few items that all fit',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ScrollSpyCases.short);
        yield* expectStatus('Reports', 'detail at rest');
    }),
);

it.live(
    'follows a page that scrolls by the overflow of its body',
    Effect.fnUntraced(function* () {
        yield* attachElement('style', { textContent: 'html, body { block-size: 100% } body { margin: 0; overflow: auto }' });
        const { expectStatus } = yield* openCase(ScrollSpyCases.page, { height: 200 });
        yield* expectStatus('Reports', 'plan at rest');
        yield* Effect.sync(() => window.scrollTo({ top: 310, behavior: 'instant' }));
        yield* expectStatus('Reports', 'plan at rest section');
    }),
);
