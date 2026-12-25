import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, assertType, describe, it } from '@effect/vitest';
import type { TuiHost } from '@rasm/tui/host';
import { TuiKeymap } from '@rasm/tui/keymap';
import { TuiOverlay } from '@rasm/tui/overlay';
import { Array, Effect, Fiber, Formatter, Function, Option, Schema, String } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { TestConsole } from 'effect/testing';
import { TestApp } from '#/test-app';

// --- [FIXTURES] ------------------------------------------------------------------------

const PRIORITIES = ['override', 'default', 'fallback'] as const;

const Shortcut = Schema.Struct({
    on: Schema.Union([Schema.Literals(['accept', 'toggle', 'dismiss', 'up', 'down']), Schema.Struct({ key: Schema.String })]),
    message: Schema.String,
    title: Schema.optional(Schema.String),
    priority: Schema.Literals(PRIORITIES).pipe(Schema.withConstructorDefault(Effect.succeed('default'))),
});

const Bound = OpenTui.component({ name: 'Bound', props: Schema.Struct({ shortcuts: Schema.Array(Shortcut), editing: Schema.optional(Schema.Boolean) }), model: Schema.String, message: Schema.String, events: Schema.String }).make({
    init: () => '',
    update: ($, message) => (message.startsWith('typed ') ? message.slice(6) : $.emit(message)),
    subscriptions: ({ props }) =>
        PRIORITIES.map((level) =>
            TuiKeymap.subscribe(
                props.shortcuts.filter(({ priority }) => priority === level),
                level,
            ),
        ),
    view: (h, text) =>
        h.box.children(
            h.input
                .style({ width: 12 })
                .focused(h.props.editing === true)
                .value(text)
                .on('input', ({ value }) => `typed ${value}`),
        ),
});

const bind = (key: string, message: string, options: Partial<Pick<typeof Shortcut.Type, 'title' | 'priority'>> = {}) => Shortcut.make({ on: { key }, message, ...options });

const hints = AtomRegistry.AtomRegistry.useSync((registry) => registry.get(TuiKeymap.shared.hints.atom));

// --- [TESTS] ---------------------------------------------------------------------------

describe('TuiKeymap', () => {
    it('starts from the first item when the current one is missing, along the steps it is given', () => {
        assert.deepStrictEqual(TuiKeymap.navigationShortcuts(['left', 'center', 'right'], 'missing', { message: String.toUpperCase, title: (pane) => `Focus ${pane}`, directions: ['right', 'left'] }), [
            { on: 'right', message: 'LEFT', title: 'Focus left' },
            { on: 'left', message: 'RIGHT', title: 'Focus right' },
        ]);
    });

    it('takes the name of an action or the id of a command for a key a user gives, and no other word', () => {
        type Name = keyof NonNullable<NonNullable<Parameters<typeof TuiHost.layerHeadless>[0]>['bindings']>;

        assertType<['accept' extends Name ? true : false, 'draft/save' extends Name ? true : false, 'acept' extends Name ? true : false]>([true, true, false]);
    });

    it.prop('wraps to both neighbours at any position of any order', { count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 12 })), position: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 11 })) }, ({ count, position }) => {
        assert.deepStrictEqual(TuiKeymap.navigationShortcuts(Array.makeBy(count, Function.identity), position % count, { message: Function.identity }), [
            { on: 'next', message: ((position % count) + 1) % count, title: undefined },
            { on: 'previous', message: ((position % count) + count - 1) % count, title: undefined },
        ]);
    });

    it.live(
        'takes the keys a user gives an action, and none where the user turns it off',
        Effect.fnUntraced(function* () {
            const shortcuts = [Shortcut.make({ on: 'accept', message: 'accept' }), Shortcut.make({ on: 'toggle', message: 'toggle' })];
            const { press, provide, emitted } = yield* TestApp.rendered(Bound, { shortcuts }, { leader: { trigger: 'ctrl+x' }, bindings: { accept: ['<leader>s', 'alt+f2'], toggle: false } });
            yield* press('return space ctrl+x s alt+f2');
            assert.deepStrictEqual(emitted(), ['accept', 'accept']);
            assert.deepStrictEqual(yield* provide(TuiKeymap.keys('accept')), ['ctrl+x s', 'alt+f2']);
            assert.strictEqual(yield* provide(TuiKeymap.format('accept')), 'ctrl+x s, alt+f2');
        }),
    );

    it.effect(
        'logs a key it cannot read and keeps the others',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TestApp.headless(OpenTuiPlay.make(Bound, { shortcuts: [Shortcut.make({ on: 'accept', message: 'accept' })] }), { bindings: { accept: ['<unknown>s', 'f2'] } });
            yield* press('f2');
            assert.deepStrictEqual(root.root.emitted, ['accept']);
            assert.include(Formatter.format(yield* TestConsole.logLines), '<unknown>');
        }),
    );

    it.live(
        'leaves printable keys, chords and the keys that move a cursor to a focused editor, and takes all of them once it blurs',
        Effect.fnUntraced(function* () {
            const keys = ['a', 'space', 'gg', 'home', 'delete', 'ctrl+b', 'ctrl+home', 'escape', 'kpenter'];
            const shortcuts = keys.map((key) => bind(key, key));
            const { root, press, type, frame, emitted } = yield* TestApp.rendered(Bound, { shortcuts, editing: true }, { width: 30, height: 2 });
            yield* type('a gg');
            yield* press('home');
            yield* type('x');
            yield* press('delete ctrl+b ctrl+home escape kpenter');
            assert.strictEqual(yield* frame, 'x gg');
            assert.deepStrictEqual(emitted(), ['ctrl+b', 'ctrl+home', 'escape', 'kpenter']);
            root.setProps({ shortcuts, editing: false });
            yield* frame;
            yield* press('a space g g home delete');
            assert.strictEqual(yield* frame, 'x gg');
            assert.deepStrictEqual(emitted().slice(4), ['a', 'space', 'gg', 'home', 'delete']);
        }),
    );

    it.effect(
        'runs the strongest binding of a key, the next once that goes, and those of an open dialog alone',
        Effect.fnUntraced(function* () {
            const layers = PRIORITIES.map((priority) => bind('x', priority, { priority }));
            const { root, press, provide } = yield* TestApp.headless(OpenTuiPlay.make(Bound, { shortcuts: layers }));
            yield* press('x');
            root.root.setProps({ shortcuts: layers.slice(1) });
            yield* press('x');
            root.root.setProps({ shortcuts: [...layers.slice(2), bind('y', 'beneath')] });
            yield* press('x');
            const answer = yield* provide(TuiOverlay.use(({ open }) => open({ content: Bound, props: { shortcuts: [bind('x', 'dialog', { priority: 'fallback' })] }, resolve: Option.some })).pipe(Effect.forkChild({ startImmediately: true })));
            yield* press('y x');
            assert.strictEqual(yield* Fiber.join(answer), 'dialog');
            yield* press('y');
            assert.deepStrictEqual(root.root.emitted, ['override', 'default', 'fallback', 'beneath']);
        }),
    );

    it.effect(
        "keeps its hints in the order they were declared, one per title with every key, those of an action last and in its host's words",
        Effect.fnUntraced(function* () {
            const shortcuts = [
                Shortcut.make({ on: 'down', message: 'down' }),
                Shortcut.make({ on: 'dismiss', message: 'dismiss' }),
                Shortcut.make({ on: 'up', message: 'up' }),
                bind('ctrl+k ctrl+s', 'save', { title: 'Save' }),
                bind('ctrl+k ctrl+o', 'open', { title: 'Open' }),
                bind('ctrl+k alt+s', 'save', { title: 'Save' }),
                bind('ctrl+b', 'files', { title: 'Files' }),
                bind('q', 'quiet'),
                bind('ctrl+k ctrl+s', 'shadowed', { title: 'Shadowed', priority: 'fallback' }),
            ];
            const { root, press, provide, frame, emitted } = yield* TestApp.rendered(Bound, { shortcuts }, { titles: { dismiss: 'Schließen', up: undefined } });
            const idle = {
                active: [
                    { keys: ['ctrl+k'], title: 'Save/Open', continues: true },
                    { keys: ['ctrl+b'], title: 'Files', continues: false },
                    { keys: ['escape'], title: 'Schließen', continues: false },
                    { keys: ['down', 'j'], title: 'Down', continues: false },
                ],
                pending: [],
            };
            assert.deepStrictEqual(yield* provide(hints), idle);
            root.setProps({ shortcuts: shortcuts.map((shortcut) => ({ ...shortcut, title: shortcut.title === 'Save' ? 'Store' : shortcut.title })) });
            root.setProps({ shortcuts });
            yield* frame;
            assert.deepStrictEqual(yield* provide(hints), idle);
            yield* press('ctrl+k');
            assert.deepStrictEqual(yield* provide(hints), {
                active: [
                    { keys: ['ctrl+s', 'alt+s'], title: 'Save', continues: false },
                    { keys: ['ctrl+o'], title: 'Open', continues: false },
                ],
                pending: ['ctrl+k'],
            });
            yield* press('escape');
            assert.deepStrictEqual(yield* provide(hints), idle);
            yield* press('ctrl+k backspace ctrl+s');
            assert.deepStrictEqual(emitted(), []);
            yield* press('ctrl+k ctrl+s');
            assert.deepStrictEqual(emitted(), ['save']);
            assert.deepStrictEqual(yield* provide(hints), idle);
        }),
    );
});
