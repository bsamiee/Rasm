import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { TuiCommands } from '@rasm/tui/commands';
import { TuiKeymap } from '@rasm/tui/keymap';
import { openCommandPalette } from '@rasm/tui/overlays/open-command-palette';
import { Effect, Fiber, Option, Schema } from 'effect';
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

const Screens = OpenTui.component({ name: 'Screens', props: Schema.Struct({ isCovered: Schema.Boolean }), model: Schema.Null, message: Schema.String }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.box.children(h.box.style({ visible: !h.props.isCovered }).children(App(h, { props: { populated: true }, onEmit: (name) => name })), h.props.isCovered && Sheet(h, {})),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('openCommandPalette', () => {
    it.live(
        'shows each searchable command under its group beside its key, checked where it is on',
        Effect.fnUntraced(function* () {
            const { press, setup } = yield* TestApp.rendered(App, { populated: true }, STAGE);
            yield* press('ctrl+p');
            const frame = yield* Effect.promise(() => setup.waitForFrame((currentFrame) => currentFrame.includes('Reload')));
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
        'tells who opened it which command ran, or none',
        Effect.fnUntraced(function* () {
            const { root, overlay, provide, press } = yield* TestApp.headless(OpenTuiPlay.make(App, { populated: true }), STAGE);
            const opened = provide(openCommandPalette({ title: 'Commands' }).pipe(Effect.forkChild({ startImmediately: true })));
            const first = yield* opened;
            yield* overlay.type('ship');
            yield* press('return');
            assert.deepStrictEqual(yield* Fiber.join(first), Option.some('project/publish'));
            const second = yield* opened;
            yield* press('escape');
            assert.deepStrictEqual(yield* Fiber.join(second), Option.none());
            assert.deepStrictEqual(root.root.emitted, ['publish']);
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
            const { root, press, frame, provide } = yield* TestApp.rendered(Screens, { isCovered: false }, STAGE);
            const readCommands = Effect.gen(function* () {
                const hintTitles = yield* provide(AtomRegistry.AtomRegistry.useSync((registry) => registry.get(TuiKeymap.shared.hints.atom).active.map(({ title }) => title)));
                yield* press('ctrl+p');
                const currentFrame = yield* frame;
                yield* press('escape');
                return { hints: ['Reload', 'Export'].filter((title) => hintTitles.includes(title)), palette: ['Reload', 'Export'].filter((title) => currentFrame.includes(title)) };
            });
            const uncoveredCommands = yield* readCommands;
            root.setProps({ isCovered: true });
            yield* frame;
            const coveredCommands = yield* readCommands;
            root.setProps({ isCovered: false });
            yield* frame;
            assert.deepStrictEqual(
                [uncoveredCommands, coveredCommands, yield* readCommands],
                [
                    { hints: ['Reload'], palette: ['Reload'] },
                    { hints: ['Export'], palette: ['Export'] },
                    { hints: ['Reload'], palette: ['Reload'] },
                ],
            );
        }),
    );
});
