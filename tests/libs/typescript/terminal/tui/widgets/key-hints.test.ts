import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { RGBA } from '@opentui/core';
import { TuiKeymap } from '@rasm/tui/keymap';
import { playTui } from '@rasm/tui/testing/play-tui';
import { KeyHints } from '@rasm/tui/widgets/key-hints';
import { Effect, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Locator } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 100, height: 24, theme: { depth: 24 } } as const;

const HintEvent = UiSchema.TaggedEnum({ Saved: {}, Cancelled: {} });

const HintCase = OpenTui.component({ name: 'HintCase', model: Schema.Null, message: HintEvent, events: HintEvent }).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    subscriptions: () => [
        TuiKeymap.subscribe([
            { on: { key: 'ctrl+k ctrl+s' }, title: 'Save project', message: HintEvent.Saved() },
            { on: { key: 'ctrl+x' }, title: 'Cancel project', message: HintEvent.Cancelled() },
        ]),
    ],
    view: (h) => h.box.children(KeyHints(h, {})),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('KeyHints', () => {
    it.effect(
        'distinguishes key prefixes from actions and restores idle hints after cancellation or completion',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* playTui(OpenTuiPlay.make(HintCase, {}), STAGE);
            const texts = () => root.root.all(Locator.tag('text')).map(Locator.textOf);
            const idle = ['ctrl+k Save project', 'ctrl+x Cancel project'];
            assert.deepStrictEqual(texts(), idle);
            const [prefix, action] = root.root.all(Locator.tag('span')).map(({ props }) => props?.['fg']);
            assertTrue(prefix instanceof RGBA && action instanceof RGBA);
            assert.isFalse(prefix.equals(action));
            yield* press('ctrl+k');
            assert.deepStrictEqual(texts(), ['ctrl+k', 'ctrl+s Save project']);
            yield* press('escape');
            assert.deepStrictEqual(texts(), idle);
            assert.deepStrictEqual(root.root.emitted, []);
            yield* press('ctrl+k');
            yield* press('ctrl+s');
            assert.deepStrictEqual(texts(), idle);
            yield* press('ctrl+x');
            assert.deepStrictEqual(root.root.emitted, [HintEvent.Saved(), HintEvent.Cancelled()]);
        }),
    );
});
