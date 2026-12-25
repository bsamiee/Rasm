import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { PanesCases } from '#/panes.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'resizes from the sizes at the press, collapses past half, and opens again by key',
    Effect.fnUntraced(function* () {
        const { keyboard, pointer, expectStatus, coordsIn } = yield* openCase(PanesCases.collapsible);
        const separator = page.getByRole('separator', { name: 'Layers width' });
        const at = coordsIn(separator);
        yield* pointer({ ...at(5, 60), keys: '[MouseLeft>]' }, at(45, 60));
        yield* expectStatus('Reports', '40 60');
        yield* pointer(at(-55, 60));
        yield* expectStatus('Reports', '20 80');
        yield* pointer(at(-95, 60), { keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', '0 100');
        yield* Effect.sync(() => separator.element().focus());
        yield* keyboard('{ArrowRight}');
        yield* expectStatus('Reports', '20 80');
        yield* keyboard('{ArrowRight}{End}');
        yield* expectStatus('Reports', '60 40');
        yield* Effect.promise(() => expect.element(separator).toHaveAttribute('aria-valuemin', '0'));
    }),
);
