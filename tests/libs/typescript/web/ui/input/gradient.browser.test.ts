import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { type Locator, page } from 'vitest/browser';
import { GradientCases } from '#/input/gradient.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const track = () => page.elementLocator(document.querySelector<HTMLElement>('[part~="InputGradient-track"]') ?? document.body);

const along = (share: number) => {
    const { width, height } = track().element().getBoundingClientRect();
    return [width * share, height / 2] as const;
};

const press = (name: string) => Effect.promise(() => page.getByRole('button', { name, exact: true }).click());

const openReady = (state: Parameters<typeof openCase>[0]) =>
    openCase(state, { style: 'inline-size: 320px; margin: 40px' }).pipe(
        Effect.tap(() =>
            Effect.promise(() =>
                expect
                    .poll(() => {
                        const element = document.querySelector('[part~="InputGradient-track"]');
                        return element instanceof HTMLElement ? element.style.touchAction : '';
                    })
                    .not.toBe(''),
            ),
        ),
    );

const focus = (locator: Locator) =>
    Effect.sync(() => {
        HTMLElement.prototype.focus.call(locator.element());
    });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'keeps the color of a stop that is dragged past another, and saves once',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openReady(GradientCases.three);
        const at = coordsIn(track());
        yield* pointer({ ...at(...along(0)), keys: '[MouseLeft>]' }, at(...along(0.2)), at(...along(0.6)));
        yield* expectStatus('Value', '#ff0000 0.3, #000000 0.6, #ffffff 1');
        yield* pointer(at(...along(0.1)));
        yield* expectStatus('Value', '#000000 0.1, #ff0000 0.3, #ffffff 1');
        yield* expectStatus('Saves', '0');
        yield* pointer(at(...along(0.5)), { keys: '[/MouseLeft]' });
        yield* expectStatus('Value', '#ff0000 0.3, #000000 0.5, #ffffff 1');
        yield* expectStatus('Saves', '1');
        yield* Effect.promise(() => expect.element(page.getByRole('textbox', { name: 'Color code' })).toHaveValue('#000000'));
    }),
);

it.live(
    'adds a stop where the bar is pressed, in the color it had there, and takes it away by a key',
    Effect.fnUntraced(function* () {
        const { keyboard, pointer, expectStatus, coordsIn } = yield* openReady(GradientCases.three);
        yield* pointer({ ...coordsIn(track())(...along(0.65)), keys: '[MouseLeft]' });
        yield* expectStatus('Value', /^#000000 0, #ff0000 0\.3, #ff[\da-f]{4} 0\.6\d*, #ffffff 1$/v);
        yield* focus(page.getByRole('slider', { name: 'Stop 3 of 4' }));
        yield* keyboard('{Delete}');
        yield* expectStatus('Value', '#000000 0, #ff0000 0.3, #ffffff 1');
    }),
);

it.live(
    'keeps focus on a stop when the last one is taken away, and never fewer than two',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard, expectStatus } = yield* openReady(GradientCases.three);
        yield* focus(page.getByRole('slider', { name: 'Stop 3 of 3' }));
        yield* keyboard('{Delete}');
        yield* expectFocus(page.getByRole('slider', { name: 'Stop 2 of 2' }));
        yield* keyboard('{Delete}');
        yield* expectStatus('Value', '#000000 0, #ff0000 0.3');
    }),
);

it.live(
    'fills the widest gap and spaces stops evenly by its buttons',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openReady(GradientCases.three);
        yield* press('Space evenly');
        yield* expectStatus('Value', '#000000 0, #ff0000 0.5, #ffffff 1');
        yield* press('Add stop');
        yield* expectStatus('Value', /^#000000 0, #[\da-f]{6} 0\.25, #ff0000 0\.5, #ffffff 1$/v);
    }),
);

it.live(
    'names each stop, its place and its color for a screen reader',
    Effect.fnUntraced(function* () {
        const { container } = yield* openReady(GradientCases.three);

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);
