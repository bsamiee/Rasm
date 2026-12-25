import '@rasm/web-ui/styles/ui.css';
import 'virtual:@rasm/web-ui/theme.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect, Number } from 'effect';
import { page } from 'vitest/browser';
import { FeedbackCases } from '#/feedback/feedback.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'says how grave a notice is, offers what to do, and keeps still about what is no news',
    Effect.fnUntraced(function* () {
        yield* openCase(FeedbackCases.notice);
        const alert = page.getByRole('alert');
        yield* Effect.promise(() => expect.element(alert).toBeVisible());
        assert.match(alert.element().textContent, /^Error: Draft not published/v);
        yield* Effect.promise(() => alert.getByRole('button', { name: 'Retry' }).click());

        yield* Effect.promise(() => expect.element(page.getByLabelText('Pressed')).toHaveTextContent('retry'));
        assert.strictEqual(alert.getByRole('link', { name: 'Show original' }).element().getAttribute('href'), '#original');
        assert.strictEqual(page.getByText('Read aloud on arrival alone').element().closest('[part~=Notice]')?.getAttribute('role'), null);
    }),
);

it.effect(
    'reads a share, a threshold and parts that add up, and moves while a share is unknown',
    Effect.fnUntraced(function* () {
        yield* openCase(FeedbackCases.progress);
        const getProgress = (role: 'progressbar' | 'meter', name: string) => page.getByRole(role, { name }).element();
        const percentages = [...(getProgress('meter', 'Storage').parentElement?.querySelectorAll('[part=FeedbackProgress-share]') ?? [])].map(({ textContent }) => globalThis.Number.parseInt(textContent, 10));
        const indeterminate = getProgress('progressbar', 'Reading file');

        assert.strictEqual(getProgress('progressbar', 'Upload').getAttribute('aria-valuetext'), '42%');
        assert.strictEqual(getProgress('meter', 'Disk').parentElement?.dataset['tone'], 'danger');
        assert.strictEqual(getProgress('meter', 'Quota').getAttribute('aria-valuetext'), '140%');
        assert.strictEqual(Number.sumAll(percentages), 100);
        assert.isFalse(indeterminate.hasAttribute('aria-valuenow'));
        assert.isAbove(indeterminate.getAnimations({ subtree: true }).length, 0);
        yield* Effect.promise(() => page.getByRole('button', { name: 'Cancel Upload' }).click());
        yield* Effect.promise(() => expect.element(page.getByLabelText('Pressed')).toHaveTextContent('cancel'));
    }),
);

it.effect(
    'speaks the line under running work once it is finished, not at each step on the way',
    Effect.fnUntraced(function* () {
        yield* openCase(FeedbackCases.progress);

        assert.strictEqual(page.getByText('4 of 10 files').element().getAttribute('aria-live'), 'off');
        assert.isFalse(page.getByText('Backup finished').element().hasAttribute('aria-live'));
    }),
);

it.effect(
    'opens a run on what failed, tells how long a step took, and leads back to a finished one',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(FeedbackCases.steps);
        yield* Effect.promise(() => expect.element(page.getByText('2 of 310 cases failed')).toBeVisible());
        const current = [...container.querySelectorAll('[aria-current=step] > [part=Steps-row]')].map(({ textContent }) => textContent);

        assert.deepStrictEqual(current, ['Running: Pages', 'Running: Plan']);
        yield* Effect.promise(() => expect.element(page.getByText('1 min, 15 sec')).toBeVisible());
        assert.strictEqual(page.getByRole('progressbar', { name: 'Order' }).element().getAttribute('aria-valuetext'), '2 of 4');
        yield* Effect.promise(() => page.getByRole('button', { name: 'Name' }).click());
        yield* Effect.promise(() => expect.element(page.getByLabelText('Pressed')).toHaveTextContent('name'));
    }),
);

it.effect(
    'reads steps in the language and digits of the page',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(FeedbackCases.persian);

        assert.include(container.textContent, 'ناموفق: ');
        assert.match(container.querySelector('time')?.textContent ?? '', /[۰-۹]/v);
    }),
);

it.effect.each([
    { state: 'covers a sample until the first value comes', fallback: FeedbackCases.first, busy: 'true', message: 'Loading Orders', visible: [], absent: ['Harbour Library'] },
    { state: 'gives the reason and a way out where nothing came', fallback: FeedbackCases.failed, busy: null, message: 'Error: Orders could not be loaded', visible: ['Retry'], absent: ['Sample order'] },
    { state: 'draws the value', fallback: FeedbackCases.loaded, busy: null, message: '', visible: ['Harbour Library'], absent: ['Sample order', 'Retry'] },
    { state: 'keeps the value while it loads again', fallback: FeedbackCases.refreshing, busy: 'true', message: '', visible: ['Harbour Library'], absent: ['Sample order'] },
    { state: 'keeps the old value beside the reason once a refresh fails', fallback: FeedbackCases.stale, busy: null, message: 'Warning: Orders could not be loaded', visible: ['Harbour Library', 'Retry'], absent: [] },
    { state: 'says that there is nothing, and what to do', fallback: FeedbackCases.empty, busy: null, message: '', visible: ['No orders', 'Place an order'], absent: ['Retry'] },
])(
    '$state',
    Effect.fnUntraced(function* ({ fallback, busy, message, visible, absent }) {
        const { container } = yield* openCase(fallback);
        const region = container.querySelector('[part=Fallback]');

        assert.strictEqual(region?.getAttribute('aria-busy'), busy);
        assert.include(container.querySelector('[role=status], [role=alert]')?.textContent ?? '', message);
        yield* Effect.forEach(visible, (text) => Effect.promise(() => expect.element(page.getByText(text, { exact: true })).toBeVisible()));
        assert.deepStrictEqual(
            absent.filter((name) => region?.textContent.includes(name) && region.querySelector('[inert]') === null),
            [],
        );
    }),
);
