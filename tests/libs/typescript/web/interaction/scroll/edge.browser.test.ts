import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { TransferCases } from '#/drag/transfer.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const review = page.getByRole('list', { name: 'Review' });

const rest = Effect.promise(() => document.body.animate([], 300).finished);

const tallPage = (overflow: 'auto' | 'hidden') =>
    Effect.acquireRelease(
        Effect.sync(() => {
            document.documentElement.style.overflow = overflow;
            document.body.style.minHeight = '3000px';
        }),
        () =>
            Effect.sync(() => {
                window.scrollTo(0, 0);
                [document.documentElement, document.body].forEach((element) => element.removeAttribute('style'));
            }),
    );

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'holds a list still until the pointer nears an edge, then pulls it to its end, past the edge too',
    Effect.fnUntraced(function* () {
        const { point, within } = yield* openCase(TransferCases.long);
        const at = within(review);
        const list = review.element();
        const scrolls = (pixels: number) => Effect.promise(() => expect.poll(() => list.scrollTop).toBeGreaterThan(pixels));
        yield* point({ ...at(100, 252), keys: '[MouseLeft>]' }, at(100, 240), at(100, 225));
        yield* rest;
        assert.strictEqual(list.scrollTop, 0);
        yield* point(at(100, 257));
        yield* scrolls(20);
        yield* point({ keys: '[/MouseLeft]' });
        yield* Effect.sync(() => list.scrollTo(0, 0));
        yield* point({ ...within(page.getByText('Plan', { exact: true }))(4, 6), keys: '[MouseLeft>]' }, at(100, 120), at(100, 250));
        yield* scrolls(20);
        yield* point(at(100, 300));
        yield* Effect.promise(() => expect.poll(() => list.scrollHeight - list.clientHeight - list.scrollTop, { timeout: 20_000 }).toBeLessThan(1));
        yield* point(at(-90, 255), { keys: '[/MouseLeft]' });
    }),
);

it.live(
    'names the place under a resting pointer again when the list turns by the wheel',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(TransferCases.long);
        const at = within(review);
        yield* point({ ...within(page.getByText('Plan', { exact: true }))(4, 6), keys: '[MouseLeft>]' }, at(100, 90), at(100, 95));
        yield* reads('Target', 'Review/R3');
        yield* Effect.sync(() => review.element().scrollBy(0, 200));
        yield* reads('Target', 'Review/R8');
        yield* point({ keys: '[/MouseLeft]' });
        yield* reads('Reports', 'pointer lifts Plan | move to Review/R8');
    }),
);

it.live(
    'hands a slow pull to the page once the list under the pointer has come to its end',
    Effect.fnUntraced(function* () {
        yield* tallPage('auto');
        const { point, within } = yield* openCase(TransferCases.long, { height: 268 });
        const at = within(review);
        yield* Effect.sync(() => review.element().scrollTo(0, review.element().scrollHeight));
        yield* point({ ...within(page.getByText('Plan', { exact: true }))(4, 6), keys: '[MouseLeft>]' }, at(100, 120), at(100, 225));
        yield* Effect.promise(() => expect.poll(() => window.scrollY).toBeGreaterThan(3));
        yield* point({ keys: '[/MouseLeft]' });
    }),
);

it.live.each([
    { overflow: 'hidden', pulls: false },
    { overflow: 'auto', pulls: true },
] as const)(
    'pulls the page behind a fixed panel by its own overflow, $overflow',
    Effect.fnUntraced(function* ({ overflow, pulls }) {
        yield* tallPage(overflow);
        const { point, within } = yield* openCase(TransferCases.board, { height: 400, style: 'position: fixed; inset: auto 0 0' });
        yield* point({ ...within(page.getByText('Plan', { exact: true }))(4, 6), keys: '[MouseLeft>]' }, { coords: { x: 60, y: 385 } }, { coords: { x: 60, y: 398 } });
        yield* rest;
        assert.strictEqual(window.scrollY > 0, pulls);
        yield* point({ keys: '[/MouseLeft]' });
    }),
);
