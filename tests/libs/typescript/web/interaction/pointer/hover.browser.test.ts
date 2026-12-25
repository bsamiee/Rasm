import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { HoverCases } from '#/pointer/hover.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const list = page.getByRole('list', { name: 'Layers' });

const press = (name: string) =>
    Effect.promise(() => {
        page.getByRole('button', { name }).element().focus();
        return userEvent.keyboard('{Enter}');
    });

const marks = (row: number) => Effect.promise(() => expect.element(list.getByRole('listitem').nth(row - 1)).toHaveAttribute('aria-current', 'true'));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'follows the pointer from row to row, never a list that scrolls under it',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(HoverCases.rows);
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

it.live(
    'gives way to a key until the pointer travels',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(HoverCases.rows);
        const at = within(list);
        yield* point(at(20, 10), at(22, 38));
        yield* reads('Reports', 'L1');
        yield* press('Next layer');
        yield* press('Next layer');
        yield* marks(3);
        yield* point(at(22, 40), at(22, 39));
        yield* marks(3);
        yield* point(at(30, 39));
        yield* reads('Reports', 'L1 L1');
        yield* marks(1);
    }),
);

it.live(
    'reports nothing while suppressed, then waits for the pointer to travel',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(HoverCases.rows);
        const at = within(list);
        yield* point(at(20, 10), at(22, 10));
        yield* reads('Reports', 'L1');
        yield* press('Hold still');
        yield* reads('Reports', 'L1 none');
        yield* point(at(22, 50));
        yield* press('Hold still');
        yield* point(at(23, 50));
        yield* reads('Reports', 'L1 none');
        yield* point(at(30, 50));
        yield* reads('Reports', 'L1 none L2');
    }),
);
