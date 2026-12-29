import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { TourCases } from '#/overlays/tour.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const expectStep = (name: string) => Effect.promise(() => expect.element(page.getByRole('heading', { name })).toHaveFocus());

const expectSpotlightOn = (id: string) =>
    Effect.promise(() =>
        expect
            .poll(
                () => {
                    const spotlight = document.querySelector('.part-Tour-spotlight')?.getBoundingClientRect();
                    const target = document.getElementById(id)?.getBoundingClientRect();
                    return spotlight === undefined || target === undefined ? undefined : { differences: (['x', 'y', 'width', 'height'] as const).map((side) => Math.abs(Math.round(spotlight[side] - target[side]))), isInView: target.top >= 0 && target.bottom <= innerHeight };
                },
                { timeout: 4000 },
            )
            .toStrictEqual({ differences: [0, 0, 0, 0], isInView: true }),
    );

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'goes from target to target in sight, passes one that is hidden, both ways, and tells how it ended',
    Effect.fnUntraced(function* () {
        const { expectStatus, pressButton } = yield* openCase(TourCases.page);
        yield* expectStep('Pick a tool');
        yield* expectSpotlightOn('tools');
        yield* pressButton('Next');
        yield* expectStep('Name a layer');
        yield* expectSpotlightOn('layers');
        yield* pressButton('Back');
        yield* expectStep('Pick a tool');
        yield* expectSpotlightOn('tools');
        yield* pressButton('Next');
        yield* expectStep('Name a layer');
        yield* pressButton('Done');
        yield* expectStatus('Steps', '0 2 0 2 finished');
        yield* Effect.promise(() => expect.element(page.getByRole('dialog')).not.toBeInTheDocument());

        expect(document.getElementById('layers')?.style.getPropertyValue('anchor-name')).toBe('');
    }),
);

it.live(
    'lets the target be used, closes by Escape, and speaks the language of its region',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus, pressButton } = yield* openCase(TourCases.persian);
        yield* expectStep('Pick a tool');
        yield* Effect.promise(() => expect.element(page.getByText(/۱ از ۳/v)).toBeVisible());
        yield* pressButton('Tools');
        yield* expectStatus('Presses', '1');
        yield* Effect.promise(() => expect.element(page.getByRole('heading', { name: 'Pick a tool' })).toBeVisible());
        yield* pressButton('بعدی');
        yield* expectStep('Name a layer');
        yield* keyboard('{Escape}');
        yield* expectStatus('Steps', '0 2 dismissed');
    }),
);
