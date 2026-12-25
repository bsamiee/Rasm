import { it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { StrokeCases } from '#/pointer/stroke.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const canvas = page.getByRole('img', { name: 'Markup' });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'draws from the press to the release at full pressure, past the edge of the sheet too',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(StrokeCases.any);
        const at = within(canvas);
        yield* point({ ...at(20, 30), keys: '[MouseLeft>]' }, at(60, 50));
        yield* reads('Reports', 'mouse from 20,30 at 1 | to 60,50 at 1');
        yield* point(at(340, 50), { keys: '[/MouseLeft]' });
        yield* reads('Reports', / \| to 340,50 at 1 \| done$/v);
    }),
);

it.live(
    'gives a stroke up on Escape and draws nothing more with it',
    Effect.fnUntraced(function* () {
        const { keys, point, reads, within } = yield* openCase(StrokeCases.any);
        const at = within(canvas);
        yield* point({ ...at(20, 30), keys: '[MouseLeft>]' });
        yield* keys('{Escape}');
        yield* point(at(60, 50), { keys: '[/MouseLeft]' }, { ...at(5, 5), keys: '[MouseLeft]' });
        yield* reads('Reports', 'mouse from 20,30 at 1 | gone by escape | mouse from 5,5 at 1 | done');
    }),
);
