import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { FieldCases } from '#/input/field.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const textbox = (name: string) => page.getByRole('textbox', { name });

const button = (name: string) => page.getByRole('button', { name });

const press = (target: { readonly element: () => Element }) => Effect.promise(() => userEvent.click(target.element()));

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([{ state: FieldCases.ltr }, { state: FieldCases.rtl }])(
    'names a control with its unit, and takes a press on the unit without leaving the control',
    Effect.fnUntraced(function* ({ state }) {
        const { keyboard, expectFocus, expectStatus, container } = yield* openCase(state);
        const weight = textbox('Weight kg');

        const unit = page.getByText('kg').last();
        yield* press(unit);
        yield* expectFocus(weight);
        yield* press(unit);
        yield* keyboard('12');
        yield* expectStatus('Blurred', '');
        yield* expectStatus('Values', 'Weight=12');
        yield* Effect.promise(() => expect.element(weight).toHaveAccessibleDescription('Packed, with its box'));

        const findings = yield* Effect.promise(() => scanAccessibility(container));

        expect(findings.filter(({ rule, outcome }) => rule !== 'color-contrast' || outcome === 'violations')).toStrictEqual([]);
    }, Effect.scoped),
);

it.live(
    'hears leaving once for a control and once for a whole group, and never for a step inside the group',
    Effect.fnUntraced(function* () {
        const { keyboard, expectFocus, expectStatus } = yield* openCase(FieldCases.ltr);

        yield* press(textbox('Code 1'));
        yield* keyboard('{Tab}');
        yield* expectStatus('Blurred', 'Code 1');
        yield* press(page.getByRole('radio', { name: 'Fast' }));
        yield* press(page.getByRole('radio', { name: 'Slow' }));
        yield* expectFocus(page.getByRole('radio', { name: 'Slow' }));
        yield* expectStatus('Blurred', 'Code 1');
        yield* press(button('Go to error'));
        yield* expectStatus('Blurred', 'Code 1 Speed');
    }, Effect.scoped),
);

it.live(
    'moves focus by a path to the wrong control of its row past the button before it, and to the chosen one of a group',
    Effect.fnUntraced(function* () {
        const { expectFocus } = yield* openCase(FieldCases.ltr);

        yield* press(button('Go to error'));
        yield* expectFocus(textbox('Code 2'));
        yield* Effect.promise(() => expect.element(textbox('Code 2')).toBeInvalid());
        yield* press(button('Go to speed'));
        yield* expectFocus(page.getByRole('radio', { name: 'Fast' }));
    }, Effect.scoped),
);

it.live(
    'keeps a waiting control readable and in reach, and says why another cannot be changed',
    Effect.fnUntraced(function* () {
        const { keyboard, expectFocus, expectStatus } = yield* openCase(FieldCases.busy);
        const weight = textbox('Weight kg');

        yield* press(weight);
        yield* keyboard('9');
        yield* expectFocus(weight);
        yield* expectStatus('Values', '');

        yield* Effect.promise(() => expect.element(textbox('Owner')).toBeDisabled());
        yield* Effect.promise(() => expect.element(textbox('Owner')).toHaveAccessibleDescription('Set by the organization'));
    }, Effect.scoped),
);
