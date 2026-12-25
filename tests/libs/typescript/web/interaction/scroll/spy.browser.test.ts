import { it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect, Stream } from 'effect';
import { page } from 'vitest/browser';
import { ScrollSpyCases } from '#/scroll/spy.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { state: 'block', to: { top: 281 }, reads: 'plan at rest section' },
    { state: 'block', to: { top: 270 }, reads: 'plan at rest' },
    { state: 'block', to: { top: 5000 }, reads: 'plan at rest notes' },
    { state: 'requested', to: { top: 5000 }, reads: 'plan at rest detail' },
    { state: 'mirrored', to: { left: -300 }, reads: 'plan at rest section' },
] as const)('rests on "$reads" in $state after a scroll to $to', ({ state, to, reads }) =>
    Effect.gen(function* () {
        const opened = yield* openCase(ScrollSpyCases[state]);
        yield* opened.reads('Reports', 'plan at rest');
        const scroller = page.getByTestId('scroller').element();
        const ended = Stream.runHead(Stream.fromEventListener(scroller, 'scrollend'));
        yield* Effect.all([ended, Effect.sync(() => scroller.scrollTo({ ...to, behavior: 'instant' }))], { concurrency: 'unbounded', discard: true });
        yield* opened.reads('Reports', reads);
    }),
);
