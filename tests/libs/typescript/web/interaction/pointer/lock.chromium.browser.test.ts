import { it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { PointerLockCases } from '#/pointer/lock.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const model = page.getByRole('application', { name: 'Model' });

const click = Effect.promise(() => userEvent.click(model));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reports a lock, the movement under it, and who ended it',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(PointerLockCases.free);
        yield* click;
        yield* reads('Reports', 'locked');
        yield* point(within(model)(100, 100), within(model)(140, 100));
        yield* reads('Travel', /^-?[1-9]/v);
        yield* click;
        yield* reads('Reports', 'locked | released requested');
        yield* click;
        yield* reads('Reports', 'locked | released requested | locked');
        document.exitPointerLock();
        yield* reads('Reports', 'locked | released requested | locked | released browser');
    }),
);
