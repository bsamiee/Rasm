import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { TuiCommands } from '@rasm/tui/commands';
import { TuiKeymap } from '@rasm/tui/keymap';
import { Effect, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Locator } from 'effect/ui/testing';
import { TestApp } from '#/test-app';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 100, height: 24, theme: { depth: 24 }, palette: { key: 'ctrl+p', title: 'Commands', placeholder: 'Find command', empty: 'No command' } } as const;

const Project = new TuiCommands({ prefix: 'project', table: { archive: { title: 'Archive', group: 'Project' }, publish: { title: 'Publish', group: 'Project', keywords: ['ship'] }, reload: { title: 'Reload', description: 'Read every file again', shortcuts: ['ctrl+r'] }, trace: { title: 'Trace', searchable: false } } });

const App = OpenTui.component({ name: 'App', props: Schema.Struct({ populated: Schema.Boolean }), model: Schema.Null, message: Schema.String, events: Schema.String }).make({
    init: () => null,
    update: ($, name) => $.emit(name),
    subscriptions: ({ props }) => [props.populated && Project.handle({ archive: { message: 'archive', enabled: false }, publish: { message: 'publish', checked: true }, reload: { message: 'reload' }, trace: { message: 'trace' } })],
    view: (h) => h.text('app'),
});

const Report = new TuiCommands({ prefix: 'report', table: { export: { title: 'Export', shortcuts: ['ctrl+e'] } } });

const Sheet = OpenTui.component({ name: 'Sheet', model: Schema.Null, message: Schema.String }).make({ init: () => null, update: ($) => $.model, subscriptions: () => [Report.handle({ export: { message: 'export' } })], view: (h) => h.text('sheet') });

const Screens = OpenTui.component({ name: 'Screens', props: Schema.Struct({ covered: Schema.Boolean }), model: Schema.Null, message: Schema.String }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.box.children(h.box.style({ visible: !h.props.covered }).children(App(h, { props: { populated: true }, onEmit: (name) => name })), h.props.covered && Sheet(h, {})),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('openCommandPalette', () => {
    it.live(
        'shows each searchable command under its group beside its key, checked where it is on',
        Effect.fnUntraced(function* () {
            const { press, setup } = yield* TestApp.rendered(App, { populated: true }, STAGE);
            yield* press('ctrl+p');
            const frame = yield* Effect.promise(() => setup.waitForFrame((drawn) => drawn.includes('Reload')));
            assert.include(frame, 'Project: Archive');
            assert.match(frame, /✓ +Project: Publish/v);
            assert.match(frame, /Quit +ctrl\+c/v);
            assert.match(frame, /Reload +ctrl\+r +Read every file again/v);
            assert.notInclude(frame, 'Trace');
        }),
    );

    it.effect(
        'runs the command found by a keyword, and offers it first the next time',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TestApp.headless(OpenTuiPlay.make(App, { populated: true }), STAGE);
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
            const { root, overlay, press } = yield* TestApp.headless(OpenTuiPlay.make(App, { populated: true }), STAGE);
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
        'says that no command matches',
        Effect.fnUntraced(function* () {
            const { overlay, press } = yield* TestApp.headless(OpenTuiPlay.make(App, { populated: false }), STAGE);
            yield* press('ctrl+p');
            yield* overlay.type('zz');
            yield* overlay.expect(Locator.text('No command')).toExist();
        }),
    );

    it.live(
        'offers neither the commands nor the keys of a screen that another one covers, and both once it is back',
        Effect.fnUntraced(function* () {
            const { root, press, frame, provide } = yield* TestApp.rendered(Screens, { covered: false }, STAGE);
            const offered = Effect.gen(function* () {
                const titles = yield* provide(AtomRegistry.AtomRegistry.useSync((registry) => registry.get(TuiKeymap.shared.hints.atom).active.map(({ title }) => title)));
                yield* press('ctrl+p');
                const drawn = yield* frame;
                yield* press('escape');
                return ['Reload', 'Export'].filter((title) => drawn.includes(title) && titles.includes(title));
            });
            assert.deepStrictEqual(yield* offered, ['Reload']);
            root.setProps({ covered: true });
            yield* frame;
            assert.deepStrictEqual(yield* offered, ['Export']);
            root.setProps({ covered: false });
            yield* frame;
            assert.deepStrictEqual(yield* offered, ['Reload']);
        }),
    );
});
