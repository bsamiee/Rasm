import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { TimeCases } from '#/input/time.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const opens = page.getByLabelText('Opens');

const type = (text: string) => Effect.promise(() => userEvent.fill(opens, text));

const placeCaret = (position: number) =>
    Effect.sync(() => {
        [opens.element()]
            .filter((element) => element instanceof HTMLInputElement)
            .forEach((input) => {
                input.focus();
                input.setSelectionRange(position, position);
            });
    });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'steps the part of a time under the caret, stays on that part, and stops at the hours it is open',
    Effect.fnUntraced(function* () {
        const { keys, reads, container } = yield* openCase(TimeCases.american);
        yield* placeCaret(0);
        yield* keys('{ArrowUp}');
        yield* reads('Value', '15:30');
        yield* keys('{ArrowUp}');
        yield* reads('Value', '16:30');
        yield* placeCaret(2);
        yield* keys('{ArrowDown}');
        yield* reads('Value', '16:15');
        yield* placeCaret(6);
        yield* keys('{ArrowDown}');
        yield* placeCaret(0);
        yield* keys('{ArrowUp}');
        yield* reads('Value', '17:15');
        yield* keys('{ArrowUp}{ArrowUp}{ArrowDown}');
        yield* reads('Value', '16:15');

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);

it.live.each([
    { state: TimeCases.american, text: '9:00 PM', refusal: /from 8:00.AM to 6:00.PM/v },
    { state: TimeCases.persian, text: '۷:۰۰', refusal: /از ۸:۰۰ تا ۱۸:۰۰/v },
])(
    'refuses a typed time outside the hours it is open, and names them',
    Effect.fnUntraced(function* ({ state, text, refusal }) {
        const { keys, reads } = yield* openCase(state);
        yield* type(text);
        yield* keys('{Enter}');
        yield* Effect.promise(() => expect.element(opens).toHaveAccessibleDescription(refusal));
        yield* reads('Value', '14:30');
        yield* type('17:00');
        yield* keys('{Enter}');
        yield* reads('Value', '17:00');
        yield* Effect.promise(() => expect.element(opens).not.toHaveAccessibleDescription());
    }),
);

it.live(
    'reads a time in Persian digits, and an emptied one as none',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(TimeCases.persian);
        yield* Effect.promise(() => expect.element(opens).toHaveValue('۱۴:۳۰'));
        yield* type('۹:۰۵');
        yield* keys('{Enter}');
        yield* reads('Value', '09:05');
        yield* type('');
        yield* keys('{Tab}');
        yield* reads('Value', 'null');
    }),
);

it.live(
    "leaves the picker to the browser's own field",
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(TimeCases.native);
        yield* type('09:15');
        yield* reads('Value', '09:15');
        yield* Effect.promise(() => expect.element(opens).toHaveAttribute('min', '08:00'));
    }),
);
