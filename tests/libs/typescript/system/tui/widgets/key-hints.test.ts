import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { assertDefined } from '@effect/vitest/utils';
import { TuiHarness } from '@rasm/tui/harness';
import { KeyMap } from '@rasm/tui/keymap';
import { KeyHints } from '@rasm/tui/widgets/key-hints';
import { Effect, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Locator } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const stage = { width: 100, height: 24, depth: 24 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const HintEvent = UiSchema.TaggedEnum({ Saved: {}, Cancelled: {} });

// --- [COMPOSITION] ---------------------------------------------------------------------

const HintCase = OpenTui.component({ name: 'HintCase', model: Schema.Null, message: HintEvent, events: HintEvent }).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    subscriptions: () => [
        KeyMap.subscribe([
            { on: { chord: 'ctrl+k ctrl+s' }, desc: 'Save project', message: HintEvent.Saved() },
            { on: { chord: 'ctrl+x' }, desc: 'Cancel project', message: HintEvent.Cancelled() },
        ]),
    ],
    view: (h) => h.box.children(KeyHints(h, { props: {} })),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/tui KeyHints', () => {
    it.effect(
        'displays active key hints and removes the pending prefix when a chord executes',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TuiHarness.play(HintCase, {}, stage);
            yield* root.expect(Locator.text('Cancel project')).toExist();
            yield* press('ctrl+k');
            yield* root.expect(Locator.text('Save project')).toExist();
            const before = root.root.all(Locator.tag('text')).map(Locator.textOf);
            assert.strictEqual(before.length, 2);
            const [prefix] = before;
            assertDefined(prefix);
            assert.match(prefix, /k$/iv);
            assert.deepStrictEqual(root.root.emitted, []);
            yield* press('ctrl+s');
            yield* root.expect(Locator.text('Cancel project')).toExist();
            yield* root.expect(Locator.text(prefix, { exact: true })).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [HintEvent.Saved()]);
        }),
    );
});
