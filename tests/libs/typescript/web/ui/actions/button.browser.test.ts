import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { ButtonCases } from '#/actions/button.cases';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';

// --- [FIXTURES] ------------------------------------------------------------------------

const button = (name: string | RegExp) => page.getByRole('button', { name, exact: true });

const press = (name: string) => Effect.promise(() => button(name).click());

const outcomes = (name: string) => () => [...document.querySelectorAll('button')].find((element) => element.querySelector('.part-label')?.textContent === name)?.querySelector('.part-outcome')?.textContent;

const readAnnouncements = (live: string) => () => [...document.querySelectorAll(`[aria-live='${live}'] > *`)].map(({ textContent }) => textContent);

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'sends its message, tells its state, and answers why it is off without sending',
    Effect.fnUntraced(function* () {
        const { container, expectStatus } = yield* openCase(ButtonCases.english);
        yield* press('Save');
        yield* press('Bold');
        yield* expectStatus('Done', 'saved bold');
        yield* press('Close');
        yield* Effect.promise(() => button('Send').click({ force: true }));
        yield* expectStatus('Done', 'saved bold closed');
        yield* Effect.promise(() => expect.element(button('Bold')).toHaveAttribute('aria-pressed', 'true'));
        yield* Effect.promise(() => expect.element(button('Send')).toHaveAccessibleDescription('Choose a file first'));
        yield* Effect.promise(() => expect.element(page.getByRole('link', { name: 'Help' })).toHaveAttribute('href', '#help'));

        expect((yield* Effect.promise(() => scanAccessibility(container))).filter(({ outcome }) => outcome === 'violations')).toStrictEqual([]);
    }),
);

it.live(
    'runs an effect once however often it is pressed, shows it wherever the action is drawn, and says how it ended',
    Effect.fnUntraced(function* () {
        yield* openCase(ButtonCases.english);
        const { width } = button('Upload').element().getBoundingClientRect();
        yield* press('Upload');
        yield* Effect.promise(() => expect.element(button('Upload')).toHaveAttribute('aria-busy', 'true'));

        expect(Math.abs(button('Upload').element().getBoundingClientRect().width - width)).toBeLessThan(1);

        yield* Effect.sync(() => {
            [button('Upload'), button('Upload again')].forEach((locator) => {
                locator.element().dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
            });
        });
        yield* Effect.promise(() => expect.poll(outcomes('Upload'), { timeout: 5000 }).toMatch(/^ Uploaded \d$/v));
        yield* Effect.promise(() => expect.poll(outcomes('Upload again')).toMatch(/^ Uploaded \d$/v));
        yield* Effect.sleep('1600 millis');

        expect(readAnnouncements('polite')()).toHaveLength(1);

        yield* Effect.promise(() => expect.poll(outcomes('Upload'), { timeout: 4000 }).toBe(''));
        yield* press('Publish');
        yield* Effect.promise(() => expect.poll(outcomes('Publish')).toBe(' The server is away'));
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Publish The server is away', exact: true })).toBeVisible());
        yield* Effect.promise(() => expect.poll(readAnnouncements('assertive')).toStrictEqual(['The server is away']));
    }),
);

it.live(
    'does what cannot be undone once it is held, by pointer or space bar, and asks whoever cannot hold',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(ButtonCases.english);
        yield* pointer({ ...coordsIn(button('Delete'))(12, 8), keys: '[MouseLeft]' });
        yield* expectStatus('Done', '');
        yield* Effect.promise(() => expect.poll(outcomes('Delete')).toBe(' Hold to confirm'));
        yield* pointer({ ...coordsIn(button('Delete'))(12, 8), keys: '[MouseLeft>]' });
        yield* expectStatus('Done', 'deleted');
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* Effect.promise(() => userEvent.keyboard('{ >}'));
        yield* expectStatus('Done', 'deleted deleted');
        yield* Effect.promise(() => userEvent.keyboard('{/ }{Enter}'));
        yield* expectStatus('Done', 'deleted deleted asked');
    }),
);

it.live(
    'lets keys reach a link that is off, which says why and leads nowhere',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard } = yield* openCase(ButtonCases.english);
        const link = page.getByRole('link', { name: 'Invoices' });
        button('Close').element().focus();
        yield* keyboard('{Tab}{Tab}');
        yield* expectFocus(link);
        yield* Effect.promise(() => expect.element(link).toHaveAccessibleDescription('Sign in first'));
        yield* keyboard('{Enter}');

        expect(location.hash).not.toBe('#invoices');
    }),
);

it.live(
    'asks to hold in the language of its region',
    Effect.fnUntraced(function* () {
        const { pointer, coordsIn } = yield* openCase(ButtonCases.persian);
        yield* pointer({ ...coordsIn(button('Delete'))(12, 8), keys: '[MouseLeft]' });
        yield* Effect.promise(() => expect.poll(outcomes('Delete')).toBe(' برای تأیید نگه دارید'));
    }),
);
