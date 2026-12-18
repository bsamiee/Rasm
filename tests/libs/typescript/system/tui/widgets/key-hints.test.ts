import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { RGBA } from '@opentui/core';
import { TuiHarness } from '@rasm/tui/harness';
import { KeyMap } from '@rasm/tui/keymap';
import { KeyHints } from '@rasm/tui/widgets/key-hints';
import { Effect, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Locator } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STAGE = { width: 100, height: 24, depth: 24 } as const;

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

describe('KeyHints', () => {
    it.effect(
        'shows the prefix and what it opens, then the idle hints again once the chord ends or Escape cancels it',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TuiHarness.play(HintCase, {}, STAGE);
            const texts = () => root.root.all(Locator.tag('text')).map(Locator.textOf);
            yield* root.expect(Locator.text('Cancel project')).toExist();
            const idle = ['ctrl+k Save project', 'ctrl+x Cancel project'];
            assert.deepStrictEqual(texts(), idle);
            yield* press('ctrl+k');
            assert.deepStrictEqual(texts(), ['ctrl+k', 'ctrl+s Save project']);
            yield* press('escape');
            assert.deepStrictEqual(texts(), idle);
            assert.deepStrictEqual(root.root.emitted, []);
            yield* press('ctrl+k');
            yield* press('ctrl+s');
            assert.deepStrictEqual(texts(), idle);
            assert.deepStrictEqual(root.root.emitted, [HintEvent.Saved()]);
        }),
    );

    it.effect(
        'colors a key that opens a chord apart from one that acts',
        Effect.fnUntraced(function* () {
            const { root } = yield* TuiHarness.play(HintCase, {}, STAGE);
            yield* root.expect(Locator.text('Cancel project')).toExist();
            const [prefix, action] = root.root.all(Locator.tag('span')).map(({ props }) => props?.['fg']);
            assertTrue(prefix instanceof RGBA && action instanceof RGBA);
            assert.isFalse(prefix.equals(action));
        }),
    );
});
