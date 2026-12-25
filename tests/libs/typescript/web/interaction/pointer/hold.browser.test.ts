import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { HoldCases } from '#/pointer/hold.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const button = page.getByRole('button', { name: 'Delete sheet' });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reports a hold once and takes the click its release would make',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(HoldCases.once);
        yield* point({ ...within(button)(20, 20), keys: '[MouseLeft>]' });
        yield* reads('Reports', 'down held 1');
        yield* Effect.promise(() => expect.element(button).toHaveAttribute('data-held'));
        yield* point({ keys: '[/MouseLeft]' });
        yield* reads('Reports', 'down held 1 up');
        yield* reads('Clicks', '0');
    }),
);

it.live(
    'repeats while the pointer stays down and stops with it',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(HoldCases.repeating);
        yield* point({ ...within(button)(20, 20), keys: '[MouseLeft>]' });
        yield* reads('Reports', /held 1 held 2 held 3/v);
        yield* point({ keys: '[/MouseLeft]' });
        yield* reads('Reports', / up$/v);
        yield* Effect.sleep('200 millis');
        yield* reads('Reports', / up$/v);
    }),
);

it.live(
    'leaves a quick press to the click',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(HoldCases.untimed);
        yield* point({ ...within(button)(20, 20), keys: '[MouseLeft]' });
        yield* reads('Reports', 'down up');
        yield* reads('Clicks', '1');
    }),
);

it.live(
    'ends where the pointer moves away before the hold',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(HoldCases.once);
        const at = within(button);
        yield* point({ ...at(20, 20), keys: '[MouseLeft>]' }, at(40, 20), { keys: '[/MouseLeft]' });
        yield* reads('Reports', 'down cancelled');
    }),
);
