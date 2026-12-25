import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { PanesCases } from '#/panes.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'resizes from the sizes at the press, collapses past half, and opens again by key',
    Effect.fnUntraced(function* () {
        const { keys, point, reads, within } = yield* openCase(PanesCases.collapsible);
        const separator = page.getByRole('separator', { name: 'Layers width' });
        const at = within(separator);
        yield* point({ ...at(5, 60), keys: '[MouseLeft>]' }, at(45, 60));
        yield* reads('Reports', '40 60');
        yield* point(at(-55, 60));
        yield* reads('Reports', '20 80');
        yield* point(at(-95, 60), { keys: '[/MouseLeft]' });
        yield* reads('Reports', '0 100');
        yield* Effect.sync(() => separator.element().focus());
        yield* keys('{ArrowRight}');
        yield* reads('Reports', '20 80');
        yield* keys('{ArrowRight}{End}');
        yield* reads('Reports', '60 40');
        yield* Effect.promise(() => expect.element(separator).toHaveAttribute('aria-valuemin', '0'));
    }),
);
