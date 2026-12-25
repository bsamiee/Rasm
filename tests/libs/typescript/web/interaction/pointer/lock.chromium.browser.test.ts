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
        const { pointer, expectStatus, coordsIn } = yield* openCase(PointerLockCases.free);
        yield* click;
        yield* expectStatus('Reports', 'locked');
        yield* pointer(coordsIn(model)(100, 100), coordsIn(model)(140, 100));
        yield* expectStatus('Travel', /^-?[1-9]/v);
        yield* click;
        yield* expectStatus('Reports', 'locked | released requested');
        yield* click;
        yield* expectStatus('Reports', 'locked | released requested | locked');
        document.exitPointerLock();
        yield* expectStatus('Reports', 'locked | released requested | locked | released browser');
    }),
);
