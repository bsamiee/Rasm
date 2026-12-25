import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { DateTime, Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { SchemaInputCases } from '#/input/schema-input.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const textbox = (name: string | RegExp) => page.getByRole('textbox', { name });

const button = (name: string | RegExp) => page.getByRole('button', { name });

const press = (target: { readonly element: () => Element }) => Effect.promise(() => userEvent.click(target.element()));

const choose = Effect.fnUntraced(function* (label: string, option: string) {
    yield* press(page.getByRole('combobox', { name: label }));
    yield* press(page.getByRole('option', { name: option }));
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'fills a form nobody laid out, every kind of field through its own input, and sends typed values',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(SchemaInputCases.ltr);
        yield* press(textbox('Recipient'));
        yield* keyboard('Ada Lovelace ');
        yield* Effect.promise(() => expect.element(textbox('Recipient')).toHaveValue('Ada Lovelace '));
        yield* press(textbox('Weight'));
        yield* keyboard('12');
        yield* press(page.getByRole('checkbox', { name: 'Insured' }));
        yield* choose('Speed', 'fast');
        yield* press(page.getByRole('checkbox', { name: 'Tuesday' }));
        yield* choose('Delivery', 'door');
        yield* press(textbox('Street'));
        yield* keyboard('Rue 1');
        yield* press(button('Send'));
        yield* expectStatus('Submitted', 'Ada Lovelace 12 true fast Tuesday A+B door');
        yield* Effect.promise(() => expect.element(textbox('Recipient')).toHaveValue('Ada Lovelace'));
    }, Effect.scoped),
);

it.live(
    'sends a day with its time, a secret and a file as the values of their fields',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(SchemaInputCases.stored);
        yield* Effect.promise(() => userEvent.fill(textbox('Departure'), '12/24/2026'));
        yield* keyboard('{Enter}');
        yield* Effect.promise(() => userEvent.fill(textbox('Time'), '09:30 am'));
        yield* keyboard('{Tab}');
        yield* press(page.getByLabelText('Token'));
        yield* keyboard('s3cret');
        yield* Effect.sync(() => {
            const clipboardData = new DataTransfer();
            clipboardData.items.add(new File([new Uint8Array(4)], 'roof.png', { type: 'image/png' }));
            button('Choose a file')
                .element()
                .dispatchEvent(Object.assign(new Event('paste', { bubbles: true, cancelable: true }), { clipboardData }));
        });
        yield* Effect.promise(() => expect.element(page.getByText('roof.png').first()).toBeVisible());
        yield* press(button('Send'));
        const departure = DateTime.makeZonedUnsafe({ year: 2026, month: 12, day: 24, hour: 9, minute: 30 }, { timeZone: DateTime.zoneMakeLocal(), adjustForTimeZone: true });
        yield* expectStatus('Submitted', `Ada 12 ${DateTime.formatIso(departure)} true fast Monday A pickup s3cret roof.png 4`);
    }, Effect.scoped),
);

it.live(
    'keeps the focus among the rows as one is removed and one is added',
    Effect.fnUntraced(function* () {
        const { expectFocus } = yield* openCase(SchemaInputCases.ltr);
        yield* press(button('Remove: Parcels 1'));
        yield* Effect.promise(() => expect.element(textbox('Code')).toHaveValue('B'));
        yield* expectFocus(textbox('Code'));
        yield* press(button('Remove: Parcels 1'));
        yield* expectFocus(button('Add'));
        yield* press(button('Add'));
        yield* expectFocus(textbox('Code'));
    }, Effect.scoped),
);

it.live.each([{ state: SchemaInputCases.ltr }, { state: SchemaInputCases.rtl }])(
    'names and groups every input in either direction',
    Effect.fnUntraced(function* ({ state }) {
        const { container } = yield* openCase(state);
        const findings = yield* Effect.promise(() => scanAccessibility(container));

        expect(findings.filter(({ rule, outcome }) => rule !== 'color-contrast' || outcome === 'violations')).toStrictEqual([]);
        expect(container.querySelectorAll('[role="group"] [role="group"]').length).toBeGreaterThan(0);
    }, Effect.scoped),
);
