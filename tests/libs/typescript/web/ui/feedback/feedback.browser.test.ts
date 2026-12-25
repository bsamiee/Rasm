import '@rasm/web-ui/styles/ui.css';
import 'virtual:@rasm/web-ui/theme.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect, Number } from 'effect';
import { page } from 'vitest/browser';
import { FeedbackCases } from '#/feedback/feedback.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'reads a share, a threshold and parts that add up, and moves while a share is unknown',
    Effect.fnUntraced(function* () {
        yield* openCase(FeedbackCases.progress);
        const progressOf = (role: 'progressbar' | 'meter', name: string) => page.getByRole(role, { name }).element();
        const percentages = [...(progressOf('meter', 'Storage').parentElement?.querySelectorAll('[part=FeedbackProgress-share]') ?? [])].map(({ textContent }) => globalThis.Number.parseInt(textContent, 10));
        const indeterminate = progressOf('progressbar', 'Reading file');

        assert.strictEqual(progressOf('progressbar', 'Upload').getAttribute('aria-valuetext'), '42%');
        assert.strictEqual(progressOf('meter', 'Disk').parentElement?.dataset['tone'], 'danger');
        assert.strictEqual(progressOf('meter', 'Quota').getAttribute('aria-valuetext'), '140%');
        assert.strictEqual(Number.sumAll(percentages), 100);
        assert.isFalse(indeterminate.hasAttribute('aria-valuenow'));
        assert.isAbove(indeterminate.getAnimations({ subtree: true }).length, 0);
        yield* Effect.promise(() => page.getByRole('button', { name: 'Cancel Upload' }).click());
        yield* Effect.promise(() => expect.element(page.getByLabelText('Pressed')).toHaveTextContent('cancel'));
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
