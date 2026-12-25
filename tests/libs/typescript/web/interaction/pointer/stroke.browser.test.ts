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
        const { pointer, expectStatus, coordsIn } = yield* openCase(StrokeCases.any);
        const at = coordsIn(canvas);
        yield* pointer({ ...at(20, 30), keys: '[MouseLeft>]' }, at(60, 50));
        yield* expectStatus('Reports', 'mouse from 20,30 at 1 | to 60,50 at 1');
        yield* pointer(at(340, 50), { keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', / \| to 340,50 at 1 \| done$/v);
    }),
);

it.live(
    'gives a stroke up on Escape and draws nothing more with it',
    Effect.fnUntraced(function* () {
        const { keyboard, pointer, expectStatus, coordsIn } = yield* openCase(StrokeCases.any);
        const at = coordsIn(canvas);
        yield* pointer({ ...at(20, 30), keys: '[MouseLeft>]' });
        yield* keyboard('{Escape}');
        yield* pointer(at(60, 50), { keys: '[/MouseLeft]' }, { ...at(5, 5), keys: '[MouseLeft]' });
        yield* expectStatus('Reports', 'mouse from 20,30 at 1 | gone by escape | mouse from 5,5 at 1 | done');
    }),
);
