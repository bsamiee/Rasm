import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { TuiKeymap } from '@rasm/tui/keymap';
import { KeyHints } from '@rasm/tui/widgets/key-hints';
import { Array, Effect, Schema } from 'effect';
import { TestApp } from '#/test-app';

// --- [FIXTURES] ------------------------------------------------------------------------

const CHORDS = Array.map([...'abcdefghijklmn'], (key, index) => ({ on: { key: `ctrl+k ${key}` }, title: `Tool ${index}`, message: null }));

const Bar = OpenTui.component({ name: 'Bar', props: Schema.Struct({ full: Schema.optional(Schema.Boolean) }), model: Schema.Null, message: Schema.Null }).make({
    init: () => null,
    update: ($) => $.model,
    subscriptions: () => [TuiKeymap.subscribe([{ on: { key: 'ctrl+b' }, title: 'Files', message: null }, { on: { key: 'ctrl+f' }, title: 'Find', message: null }, { on: 'accept', title: 'Open', message: null }, { on: 'down', title: 'Next file', message: null }, ...CHORDS])],
    view: (h) => h.box.style({ flexDirection: 'row', gap: 1 }).children(h.text.style({ flexShrink: 0 }).children('Ready'), KeyHints(h, { props: { full: h.props.full } })),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('KeyHints', () => {
    it.live(
        'draws whole hints as far as its line reaches and says that there are more, through a resize',
        Effect.fnUntraced(function* () {
            const { frame, act, setup } = yield* TestApp.rendered(Bar, {}, { width: 48, height: 4 });
            assert.strictEqual(yield* frame, 'Ready ctrl+b Files  ctrl+f Find  enter Open  …');
            yield* act(() => setup.resize(36, 4));
            assert.strictEqual(yield* frame, 'Ready ctrl+b Files  ctrl+f Find  …');
            yield* act(() => setup.resize(48, 4));
            assert.strictEqual(yield* frame, 'Ready ctrl+b Files  ctrl+f Find  enter Open  …');
        }),
    );

    it.live(
        'lists every key behind a prefix over as many lines as it takes, and one line again after it',
        Effect.fnUntraced(function* () {
            const { frame, press } = yield* TestApp.rendered(Bar, {}, { width: 60, height: 6 });
            const idle = yield* frame;
            yield* press('ctrl+k');
            const currentFrame = yield* frame;
            assert.include(currentFrame, 'ctrl+k');
            assert.deepStrictEqual(
                CHORDS.filter(({ title }) => !currentFrame.includes(title)),
                [],
            );
            yield* press('escape');
            assert.strictEqual(yield* frame, idle);
        }),
    );

    it.live(
        'names every key of an action in its full form',
        Effect.fnUntraced(function* () {
            const { frame } = yield* TestApp.rendered(Bar, { full: true }, { width: 60, height: 6 });
            assert.include(yield* frame, 'down, j Next file');
        }),
    );
});
