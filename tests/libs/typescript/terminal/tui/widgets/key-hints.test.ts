import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { RGBA } from '@opentui/core';
import { TuiKeymap } from '@rasm/tui/keymap';
import { KeyHints } from '@rasm/tui/widgets/key-hints';
import { Effect, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Locator } from 'effect/ui/testing';
import { headlessApp } from '#/headless-app';
import { renderedApp } from '#/rendered-app';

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
    view: (h) => h.box.style({ flexDirection: 'row', gap: 1 }).children(h.text.style({ flexShrink: 0 }).children('Ready'), KeyHints(h, {})),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('KeyHints', () => {
    it.effect(
        'distinguishes key prefixes from actions and restores idle hints after cancellation or completion',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* headlessApp(OpenTuiPlay.make(HintCase, {}), STAGE);
            const texts = () => root.root.all(Locator.tag('text')).map(Locator.textOf).slice(1);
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

    it.live(
        'draws the hints its line has room for beside other text, and no part of the next',
        Effect.fnUntraced(function* () {
            const { frame } = yield* renderedApp(HintCase, {}, { ...STAGE, width: 40, height: 2 });
            assert.strictEqual((yield* frame).trim(), 'Ready ctrl+k Save project');
        }),
    );
});
