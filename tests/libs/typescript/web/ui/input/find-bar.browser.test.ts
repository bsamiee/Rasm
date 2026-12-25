import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { nextFrame } from '@rasm/testing/web/next-frame';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, Effect } from 'effect';
import { vi } from 'vitest';
import { page } from 'vitest/browser';
import { FindBarCases } from '#/input/find-bar.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const pattern = page.getByRole('textbox', { name: 'Find', exact: true });

const hasStatus = (text: string) => Effect.promise(() => expect.element(page.getByRole('status').first()).toHaveTextContent(text));

const click = (name: string) => Effect.promise(() => page.getByRole('button', { name, exact: true }).click());

const readHighlight = (name: string) => Array.fromIterable(CSS.highlights.get(name) ?? []).flatMap((range) => (range instanceof Range ? [range.cloneContents().textContent] : []));

const highlights = (name: string, texts: readonly string[]) => Effect.promise(() => vi.waitFor(() => expect(readHighlight(name)).toStrictEqual(texts)));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'marks each match in the text it reads, also over elements, and brings the active one into view',
    Effect.fnUntraced(function* () {
        const { keyboard, expectFocus } = yield* openCase(FindBarCases.prose);
        yield* expectFocus(pattern);
        yield* keyboard('wall');
        yield* hasStatus('3 results');
        yield* highlights('find', ['wall', 'wall', 'wall']);
        yield* keyboard('{Enter}');
        yield* hasStatus('1 of 3');
        yield* keyboard('{Shift>}{Enter}{/Shift}');
        yield* hasStatus('3 of 3');
        yield* highlights('find-active', ['wall']);
        const article = page.getByRole('article').element().getBoundingClientRect();
        const [active] = CSS.highlights.get('find-active') ?? [];
        assert.instanceOf(active, Range);
        const { top, bottom } = active.getBoundingClientRect();
        assert.isAtLeast(top, article.top);
        assert.isAtMost(bottom, article.bottom);

        yield* click('Revise');
        yield* hasStatus('3 of 4');
        yield* click('Match case');
        yield* click('Whole word');
        yield* hasStatus('2 of 3');
    }),
);

it.live(
    'takes the field and its text in the press itself, and leaves what is typed at once after it',
    Effect.fnUntraced(function* () {
        const { mod, keyboard } = yield* openCase(FindBarCases.prose);
        yield* keyboard('wall');
        yield* hasStatus('3 results');
        const field = pattern.element();
        assert.instanceOf(field, HTMLInputElement);
        field.blur();
        ['keydown', 'keyup', 'keydown', 'keyup'].forEach((type) => {
            document.body.dispatchEvent(new KeyboardEvent(type, { key: 'f', code: 'KeyF', ctrlKey: mod === 'Control', metaKey: mod === 'Meta', bubbles: true, cancelable: true, composed: true }));
        });
        assert.strictEqual(document.activeElement, field);
        field.setRangeText('b', field.selectionStart ?? 0, field.selectionEnd ?? 0, 'end');
        field.dispatchEvent(new InputEvent('input', { inputType: 'insertText', data: 'b', bubbles: true, composed: true }));
        yield* nextFrame;
        yield* keyboard('ay');
        yield* Effect.promise(() => expect.element(pattern).toHaveValue('bay'));
    }),
);

it.live(
    'empties its field on the first Escape, closes on the second and leaves no mark',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(FindBarCases.prose);
        yield* keyboard('wall{Escape}');
        yield* Effect.promise(() => expect.element(pattern).toHaveValue(''));
        yield* highlights('find', []);
        yield* expectStatus('State', 'open');
        yield* keyboard('{Escape}');
        yield* expectStatus('State', 'closed');
    }),
);

it.live(
    'replaces one match, then all, and keeps focus on the button that has nothing left to do',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus, expectFocus } = yield* openCase(FindBarCases.draft);
        yield* keyboard('wall{Enter}');
        yield* hasStatus('1 of 2');
        yield* Effect.promise(() => page.getByRole('textbox', { name: 'Replace with' }).fill('partition'));
        yield* keyboard('{Enter}');
        yield* expectStatus('Text', 'partition A, wall B, floor');
        yield* hasStatus('1 of 1');
        yield* click('Replace all');
        yield* expectStatus('Text', 'partition A, partition B, floor');
        yield* hasStatus('No results');
        yield* expectFocus(page.getByRole('button', { name: 'Replace all' }));
    }),
);

it.live(
    'shows the count of another engine, and asks it for the next match',
    Effect.fnUntraced(function* () {
        const { keyboard } = yield* openCase(FindBarCases.remote);
        yield* keyboard('wall');
        yield* hasStatus('1 of 7');
        yield* click('Next match');
        yield* hasStatus('2 of 7');
        yield* keyboard('{Shift>}{Tab}{/Shift}');
        yield* click('Next match');
        yield* hasStatus('Searching…');
    }),
);

it.live(
    'steps and takes focus back by keys, also in a dialog that holds every key of the page',
    Effect.fnUntraced(function* () {
        const { keyboard, pressShortcut, expectFocus } = yield* openCase(FindBarCases.dialog);
        yield* keyboard('wall{Enter}');
        yield* hasStatus('1 of 2');
        yield* pressShortcut('g');
        yield* hasStatus('2 of 2');
        yield* keyboard('{Tab}');
        yield* pressShortcut('f');
        yield* expectFocus(pattern);
    }),
);

it.live(
    'passes the accessibility rules with matches and with a broken expression',
    Effect.fnUntraced(function* () {
        const { keyboard } = yield* openCase(FindBarCases.draft);
        yield* keyboard('wall{Enter}');
        yield* hasStatus('1 of 2');

        expect(yield* Effect.promise(() => scanAccessibility(document.body))).toStrictEqual([]);

        yield* click('Regular expression');
        yield* Effect.promise(() => pattern.fill('('));
        yield* Effect.promise(() => expect.element(pattern).toBeInvalid());

        expect(yield* Effect.promise(() => scanAccessibility(document.body))).toStrictEqual([]);
    }),
);
