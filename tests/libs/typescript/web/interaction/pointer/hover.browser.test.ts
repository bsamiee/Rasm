import { it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { HoverCases } from '#/pointer/hover.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'follows the pointer from row to row, never a list that scrolls under it',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(HoverCases.rows);
        const list = page.getByRole('list', { name: 'Layers' });
        const at = within(list);
        yield* point(at(20, 10), at(22, 10), at(22, 50));
        yield* reads('Reports', 'L1 L2');
        list.element().scrollBy({ top: 80, behavior: 'instant' });
        yield* Effect.sleep('150 millis');
        yield* reads('Reports', 'L1 L2');
        yield* point(at(23, 50));
        yield* reads('Reports', 'L1 L2 L4');
        yield* point(at(23, 300));
        yield* reads('Reports', 'L1 L2 L4 none');
    }),
);
