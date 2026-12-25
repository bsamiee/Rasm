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
        const { keys, reads } = yield* openCase(ShortcutCases.empty);
        yield* says('Record shortcut');
        yield* start;
        yield* keys('{Control>}');
        yield* says('Ctrl');
        yield* keys('e{/Control}');
        yield* says('Ctrl+E');
        yield* reads('Reports', 'Mod+E');
        yield* shows('Already used by Export sheet');

        yield* keys('{Control>}e{/Control}');
        yield* reads('Reports', 'Mod+E, exported');
    }),
);

it.live(
    'says why keys are refused and goes on listening, and Escape keeps what was there',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ShortcutCases.held);
        yield* says('Ctrl+K');
        yield* start;
        yield* keys('e');
        yield* shows('Include Control, Alt or the Windows key');
        yield* keys('{Control>}l{/Control}');
        yield* shows('This shortcut is not available');
        yield* keys('{Escape}');
        yield* says('Ctrl+K');
        yield* reads('Reports', '');

        yield* start;
        yield* keys('{Control>}p{/Control}');
        yield* shows('Already used by Print sheet');
        yield* reads('Reports', 'Mod+P');
    }),
);

it.live(
    'takes back a shortcut by Backspace and by its button',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ShortcutCases.held);
        yield* start;
        yield* keys('{Backspace}');
        yield* reads('Reports', 'cleared');
        yield* start;
        yield* keys('{Control>}j{/Control}');
        yield* click('Clear shortcut');
        yield* says('Record shortcut');
        yield* reads('Reports', 'cleared, Mod+J, cleared');
    }),
);

it.live(
    'records keys pressed one after another, and one alone by Enter',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ShortcutCases.sequence);
        yield* start;
        yield* keys('g');
        yield* says('G');
        yield* keys('l');
        yield* reads('Reports', 'G L');
        yield* start;
        yield* keys('{Control>}j{/Control}{Enter}');
        yield* reads('Reports', 'G L, Mod+J');
    }),
);

it.live(
    'stops when focus leaves, and passes the accessibility rules at rest and listening',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ShortcutCases.held);
        yield* start;

        expect(yield* Effect.promise(() => scanAccessibility(document.body))).toStrictEqual([]);

        yield* keys('{Tab}');
        yield* says('Ctrl+K');
        yield* keys('{Control>}m{/Control}');
        yield* reads('Reports', '');

        expect(yield* Effect.promise(() => scanAccessibility(document.body))).toStrictEqual([]);
    }),
);
