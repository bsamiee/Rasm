import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import '@rasm/web-media/view/picture.css';
import { assert, expect, it } from '@effect/vitest';
import { holdRequests } from '@rasm/testing/web/hold-requests';
import { openCase } from '@rasm/testing/web/open-case';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { PictureCases } from '#/view/picture.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const painted = (fill: string) => ({ type: 'image/svg+xml', body: `<svg xmlns="http://www.w3.org/2000/svg" width="240" height="160"><rect width="240" height="160" fill="${fill}"/></svg>` });

const facade = page.getByRole('img', { name: 'Courtyard facade' });

const drawn = Effect.suspend(() => Effect.map(pixelsOf(facade.element()), (pixels) => pixels.at(120, 80)));

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { state: PictureCases.retained, first: 'teal', next: 'orange', meanwhile: [0, 128, 128], after: [255, 165, 0] },
    { state: PictureCases.replaced, first: 'navy', next: 'gold', meanwhile: [200, 200, 200], after: [255, 215, 0] },
] as const)(
    'paints $meanwhile over $first while $next loads, then $next',
    Effect.fnUntraced(function* ({ state, first, next, meanwhile, after }) {
        const { answer } = yield* holdRequests('https://pictures.test');
        const { expectStatus } = yield* openCase(state);
        yield* answer(first, painted(first));
        yield* expectStatus('Heard', 'Loaded');
        yield* Effect.promise(() => page.getByRole('button', { name: 'Show the edited version' }).click());
        yield* expectStatus('Heard', 'Loaded Reloaded');

        assert.deepStrictEqual(yield* drawn, meanwhile);

        yield* answer(next, painted(next));
        yield* expectStatus('Heard', 'Loaded Reloaded Loaded');

        assert.deepStrictEqual(yield* drawn, after);
    }),
);

it.live(
    'loads a picture that failed again once the connection returns, and at no other time',
    Effect.fnUntraced(function* () {
        const { answer, asked, connection, refuse } = yield* holdRequests('https://pictures.test');
        const { expectStatus } = yield* openCase(PictureCases.interrupted);
        yield* refuse('purple');
        yield* Effect.promise(() => expect.element(page.getByRole('status').getByText('Courtyard facade', { exact: true })).toBeVisible());
        yield* connection(true);
        yield* Effect.addFinalizer(() => connection(false));

        assert.deepStrictEqual(asked(), ['purple']);

        yield* connection(false);
        yield* expectStatus('Heard', 'FailedLoad Reloaded');
        yield* answer('purple', painted('purple'));
        yield* expectStatus('Heard', 'FailedLoad Reloaded Loaded');

        assert.deepStrictEqual(
            [asked(), yield* drawn],
            [
                ['purple', 'purple'],
                [128, 0, 128],
            ],
        );
    }),
);
