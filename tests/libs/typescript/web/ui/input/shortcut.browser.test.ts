import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { ShortcutCases } from '#/input/shortcut.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const control = page.getByRole('button', { name: 'Open the sheet list', exact: false });

const says = (text: string) => Effect.promise(() => expect.element(control).toHaveTextContent(text));

const click = (name: string) => Effect.promise(() => page.getByRole('button', { name, exact: true }).click());

const start = Effect.andThen(
    Effect.promise(() => control.click()),
    says('Press keys, or Escape to stop'),
);

const shows = (text: string) => Effect.promise(() => expect.element(page.getByText(text)).toBeVisible());

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'records the keys a person presses, while the page keeps still, and names who holds them already',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(ShortcutCases.empty);
        yield* says('Record shortcut');
        yield* start;
        yield* keyboard('{Control>}');
        yield* says('Ctrl');
        yield* keyboard('e{/Control}');
        yield* says('Ctrl+E');
        yield* expectStatus('Reports', 'Mod+E');
        yield* shows('Already used by Export sheet');

        yield* keyboard('{Control>}e{/Control}');
        yield* expectStatus('Reports', 'Mod+E, exported');
    }),
);

it.live(
    'says why keys are refused and goes on listening, and Escape keeps what was there',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(ShortcutCases.held);
        yield* says('Ctrl+K');
        yield* start;
        yield* keyboard('e');
        yield* shows('Include Control, Alt or the Windows key');
        yield* keyboard('{Control>}l{/Control}');
        yield* shows('This shortcut is not available');
        yield* keyboard('{Escape}');
        yield* says('Ctrl+K');
        yield* expectStatus('Reports', '');

        yield* start;
        yield* keyboard('{Control>}p{/Control}');
        yield* shows('Already used by Print sheet');
        yield* expectStatus('Reports', 'Mod+P');
    }),
);

it.live(
    'takes back a shortcut by Backspace and by its button',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(ShortcutCases.held);
        yield* start;
        yield* keyboard('{Backspace}');
        yield* expectStatus('Reports', 'cleared');
        yield* start;
        yield* keyboard('{Control>}j{/Control}');
        yield* click('Clear shortcut');
        yield* says('Record shortcut');
        yield* expectStatus('Reports', 'cleared, Mod+J, cleared');
    }),
);

it.live(
    'records keys pressed one after another, and one alone by Enter',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(ShortcutCases.sequence);
        yield* start;
        yield* keyboard('g');
        yield* says('G');
        yield* keyboard('l');
        yield* expectStatus('Reports', 'G L');
        yield* start;
        yield* keyboard('{Control>}j{/Control}{Enter}');
        yield* expectStatus('Reports', 'G L, Mod+J');
    }),
);

it.live(
    'stops when focus leaves, and passes the accessibility rules at rest and listening',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(ShortcutCases.held);
        yield* start;

        expect(yield* Effect.promise(() => scanAccessibility(document.body))).toStrictEqual([]);

        yield* keyboard('{Tab}');
        yield* says('Ctrl+K');
        yield* keyboard('{Control>}m{/Control}');
        yield* expectStatus('Reports', '');

        expect(yield* Effect.promise(() => scanAccessibility(document.body))).toStrictEqual([]);
    }),
);

it.live(
    'records keys pressed at once with the press that asks for them',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ShortcutCases.empty);
        const press = (type: string, init: KeyboardEventInit) => control.element().dispatchEvent(new KeyboardEvent(type, { ...init, bubbles: true, cancelable: true, composed: true }));
        control.element().dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
        press('keydown', { key: 'Control', code: 'ControlLeft', ctrlKey: true });
        press('keydown', { key: 'e', code: 'KeyE', ctrlKey: true });
        press('keyup', { key: 'e', code: 'KeyE', ctrlKey: true });
        press('keyup', { key: 'Control', code: 'ControlLeft' });
        yield* expectStatus('Reports', 'Mod+E');
    }),
);
