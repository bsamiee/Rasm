import { expect, it } from '@effect/vitest';
import { actWhenDrawn } from '@rasm/testing/web/act-when-drawn';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { CheckboxCases } from '#/input/checkbox.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const layers = page.getByRole('checkbox', { name: 'All layers' });

const grid = page.getByRole('switch', { name: 'Show grid' });

const press = (target: { readonly element: () => Element }) => Effect.promise(() => userEvent.click(target.element()));

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([{ state: CheckboxCases.ltr }, { state: CheckboxCases.rtl }])(
    'shows a mix until a press ticks all, turns a switch from its label, and sends the form by Enter',
    Effect.fnUntraced(function* ({ state }) {
        const { keyboard, expectStatus } = yield* openCase(state);
        yield* Effect.promise(() => expect.element(layers).toBePartiallyChecked());
        yield* press(layers);
        yield* expectStatus('Values', 'true false 0');
        yield* Effect.promise(() => expect.element(layers).toBeChecked());
        yield* press(page.getByText('Show grid'));
        yield* expectStatus('Values', 'true true 0');
        yield* press(layers);
        yield* keyboard('{Enter}');
        yield* expectStatus('Values', 'false true 1');
        yield* Effect.promise(() => expect.element(page.getByRole('checkbox', { name: 'Watermark' })).toHaveAccessibleDescription('Set by the organization'));
    }),
);

it.live(
    'keeps a mix that a press leaves as it is',
    Effect.fnUntraced(function* () {
        const { expectFocus } = yield* openCase(CheckboxCases.ltr);
        const guides = page.getByRole('checkbox', { name: 'Guides' });
        yield* press(guides);
        yield* expectFocus(guides);
        yield* Effect.promise(() => expect.element(guides).toBePartiallyChecked());
    }),
);

it.live(
    'keeps a switch as it is while its last change is on its way',
    Effect.fnUntraced(function* () {
        const { expectFocus, expectStatus, container } = yield* openCase(CheckboxCases.busy);
        yield* press(grid);
        yield* expectFocus(grid);
        yield* press(layers);
        yield* expectStatus('Values', 'true false 0');
        yield* Effect.promise(() => expect.element(grid).not.toBeChecked());

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);

it.live(
    'shows a mix as it appears',
    Effect.fnUntraced(function* () {
        const { answer } = yield* actWhenDrawn('input[type="checkbox"]', (element) => element instanceof HTMLInputElement && element.indeterminate);
        yield* openCase(CheckboxCases.ltr);

        expect(yield* answer).toBe(true);
    }),
);
