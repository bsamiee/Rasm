import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { MenuCases } from '#/actions/menu.cases';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';

// --- [FIXTURES] ------------------------------------------------------------------------

const press = (name: string) => Effect.promise(() => page.getByRole('button', { name, exact: true }).click());

const row = (name: string) => page.getByRole('menuitem', { name, exact: true });

const shows = (name: string) => Effect.promise(() => expect.element(row(name)).toBeVisible());

const closes = () => Effect.promise(() => expect.element(page.getByRole('menu').first()).not.toBeInTheDocument());

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'picks a row by its keys, tells checks and choices, and gives focus back to its trigger',
    Effect.fnUntraced(function* () {
        const { container, focused, keys, reads } = yield* openCase(MenuCases.english);
        yield* press('Drawing');
        yield* shows('Copy');
        yield* Effect.promise(() => expect.element(row('Copy')).toHaveAttribute('aria-keyshortcuts', expect.stringMatching(/\+C$/v)));
        yield* Effect.promise(() => expect.element(row('Send')).toHaveAccessibleDescription('Only its owner sends it'));
        yield* Effect.promise(() => expect.element(page.getByRole('group', { name: 'Align' }).getByRole('menuitemradio', { name: 'Left' })).toHaveAttribute('aria-checked', 'true'));
        yield* Effect.promise(() => expect.element(page.getByRole('group', { name: 'Show' }).getByRole('menuitemcheckbox', { name: 'Grid' })).toHaveAttribute('aria-checked', 'true'));
        yield* Effect.promise(() => expect.element(row('Help')).toHaveAttribute('href', '#help'));

        expect((yield* Effect.promise(() => scanAccessibility(container))).filter(({ outcome }) => outcome === 'violations')).toStrictEqual([]);

        yield* Effect.promise(() => page.getByRole('menuitemradio', { name: 'Right' }).click());
        yield* closes();
        yield* reads('Done', 'Right');
        yield* focused(page.getByRole('button', { name: 'Drawing', exact: true }));
        yield* keys('{Enter}');
        yield* shows('Copy');
        yield* keys('{Enter}');
        yield* reads('Done', 'Right Copy');
    }),
);

it.live(
    'runs an effect in its row and stays open for its outcome, asks before a held action, and leaves an empty menu shut',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(MenuCases.english);
        yield* press('Drawing');
        yield* Effect.promise(() => row('Export').click());
        yield* Effect.promise(() => expect.poll(() => document.querySelector("[part~='Menu-popup'] [data-outcome='success']")?.textContent).toBe(' Exported'));
        yield* Effect.promise(() => row('Delete').click());
        yield* closes();
        yield* reads('Done', 'asked');
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Nothing' })).toBeDisabled());
    }),
);

it.live.each(['english', 'persian'] as const)(
    'opens a submenu by the arrow of its side and comes back by the other, in %s',
    Effect.fnUntraced(function* (language) {
        const { keys, reads } = yield* openCase(MenuCases[language]);
        const [deeper, back] = language === 'persian' ? ['{ArrowLeft}', '{ArrowRight}'] : ['{ArrowRight}', '{ArrowLeft}'];
        yield* Effect.sync(() => document.querySelector('button')?.focus());
        yield* keys('{Enter}');
        yield* shows('Copy');
        yield* keys('s');
        yield* keys('h');
        yield* Effect.promise(() => expect.element(row('Share')).toHaveAttribute('data-highlighted'));
        yield* keys(deeper);
        yield* shows('Mail');
        yield* keys(back);
        yield* Effect.promise(() => expect.element(row('Mail')).not.toBeInTheDocument());
        yield* keys(deeper);
        yield* shows('Mail');
        yield* keys('{ArrowDown}{Enter}');
        yield* closes();
        yield* reads('Done', 'Chat');
    }),
);

it.live(
    'finds a row by what is typed, says when none is left, and keeps the own action of a split menu first',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(MenuCases.english);
        yield* press('Find');
        yield* Effect.promise(() => expect.element(page.getByRole('searchbox', { name: 'Find an action' })).toHaveFocus());
        yield* keys('pri');
        yield* Effect.promise(() => expect.element(row('Open')).not.toBeInTheDocument());
        yield* keys('q');
        yield* Effect.promise(() => expect.element(page.getByText('No results')).toBeVisible());
        yield* keys('{Backspace}{Enter}');
        yield* reads('Done', 'Print');
        yield* press('Save');
        yield* Effect.promise(() => page.getByRole('menuitem').first().click());
        yield* reads('Done', 'Print Save');
    }),
);

it.live(
    'opens where a place is pressed for its menu, and moves along a bar of menus',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(MenuCases.english);
        yield* Effect.promise(() => page.getByText('Canvas').click({ button: 'right' }));
        yield* Effect.promise(() => row('Paste').click());
        yield* reads('Done', 'Paste');
        yield* Effect.promise(() => page.getByRole('menubar').getByRole('menuitem', { name: 'File' }).click());
        yield* shows('New');
        yield* keys('{ArrowRight}');
        yield* shows('Zoom');
        yield* keys('{Enter}');
        yield* reads('Done', 'Paste Zoom');
    }),
);

it.live(
    'opens a menu whose rows are all off to say why, and names a menu that no button opens',
    Effect.fnUntraced(function* () {
        const { keys } = yield* openCase(MenuCases.english);
        yield* press('Archive');
        yield* Effect.promise(() => expect.element(row('Close the year')).toHaveAccessibleDescription('Two invoices are open'));
        yield* keys('{Escape}');
        yield* closes();
        yield* Effect.promise(() => page.getByText('Canvas').click({ button: 'right' }));
        yield* Effect.promise(() => expect.element(page.getByRole('menu')).toHaveAccessibleName('Canvas'));
    }),
);
