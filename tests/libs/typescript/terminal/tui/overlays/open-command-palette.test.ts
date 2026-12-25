import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { TuiCommands } from '@rasm/tui/commands';
import { Effect, Schema } from 'effect';
import { Locator } from 'effect/ui/testing';
import { headlessApp } from '#/headless-app';
import { renderedApp } from '#/rendered-app';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 100, height: 24, theme: { depth: 24 }, palette: { key: 'ctrl+p', title: 'Commands', placeholder: 'Find command', empty: 'No command' } } as const;

const Project = new TuiCommands({ prefix: 'project', table: { archive: { title: 'Archive', group: 'Project' }, publish: { title: 'Publish', group: 'Project', keywords: ['ship'] }, reload: { title: 'Reload', shortcuts: ['ctrl+r'] }, trace: { title: 'Trace', searchable: false } } });

const App = OpenTui.component({ name: 'App', props: Schema.Struct({ populated: Schema.Boolean }), model: Schema.Null, message: Schema.String, events: Schema.String }).make({
    init: () => null,
    update: ($, name) => $.emit(name),
    subscriptions: ({ props }) => [props.populated && Project.handle({ archive: { message: 'archive', enabled: false }, publish: { message: 'publish', checked: true }, reload: { message: 'reload' }, trace: { message: 'trace' } })],
    view: (h) => h.text('app'),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('openCommandPalette', () => {
    it.live(
        'shows each searchable command under its group beside its key, checked where it is on',
        Effect.fnUntraced(function* () {
            const { press, setup } = yield* renderedApp(App, { populated: true }, STAGE);
            yield* press('ctrl+p');
            const frame = yield* Effect.promise(() => setup.waitForFrame((drawn) => drawn.includes('Reload')));
            assert.include(frame, 'Project: Archive');
            assert.include(frame, '✓ Project: Publish');
            assert.match(frame, /Reload +ctrl\+r/v);
            assert.notInclude(frame, 'Trace');
        }),
    );

    it.effect(
        'runs the command found by a keyword, and offers it first the next time',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* headlessApp(OpenTuiPlay.make(App, { populated: true }), STAGE);
            yield* press('ctrl+p');
            yield* overlay.type('ship');
            yield* press('return');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, ['publish']);
            yield* press('ctrl+p');
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, ['publish', 'publish']);
        }),
    );

    it.effect(
        'stays open on a disabled command until Escape closes it',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* headlessApp(OpenTuiPlay.make(App, { populated: true }), STAGE);
            yield* press('ctrl+p');
            yield* overlay.type('Archive');
            yield* press('return');
            yield* overlay.expect(Locator.tag('input')).toHaveValue('Archive');
            yield* press('escape');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, []);
        }),
    );

    it.effect(
        'says there is no command',
        Effect.fnUntraced(function* () {
            const { overlay, press } = yield* headlessApp(OpenTuiPlay.make(App, { populated: false }), STAGE);
            yield* press('ctrl+p');
            yield* overlay.expect(Locator.text('No command')).toExist();
        }),
    );
});
