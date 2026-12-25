import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { TuiCommands } from '@rasm/tui/commands';
import { TuiKeymap } from '@rasm/tui/keymap';
import { TuiQuestion } from '@rasm/tui/overlays/question';
import { Deferred, Effect, Fiber, Layer, MutableRef, Schema } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Locator } from 'effect/ui/testing';
import { headlessApp } from '#/headless-app';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 60, height: 18 };

const Draft = new TuiCommands({ prefix: 'draft', table: { save: { title: 'Save draft', shortcuts: ['ctrl+s'] }, remove: { title: 'Remove entry', group: 'Entries', shortcuts: ['ctrl+d', 'delete'] }, publish: { title: 'Publish' } } });

const Editor = OpenTui.component({ name: 'Editor', props: Schema.Struct({ busy: Schema.optional(Schema.Boolean) }), model: Schema.Int, message: Schema.Union([Schema.Int, Schema.Literal('beneath')]), events: Schema.Union([Schema.Int, Schema.Literal('beneath')]) }).make({
    init: () => 1,
    update: ($, message) => (message === 'beneath' ? $.emit(message) : $.set(message).emit(message)),
    subscriptions: ({ model, props }) => [TuiKeymap.subscribe([{ on: { key: 'ctrl+s' }, message: 'beneath' }], 'fallback'), Draft.handle({ save: { message: model * 2, enabled: props.busy !== true }, remove: { message: 0 } })],
    view: (h, count) => h.text(`count:${count}`),
});

const listed = AtomRegistry.AtomRegistry.useSync((registry) => registry.get(TuiKeymap.commands).map(({ id, title, keys, enabled, checked, reachable }) => ({ id, title, keys, enabled, checked, reachable })));

// --- [TESTS] ---------------------------------------------------------------------------

describe('TuiCommands', () => {
    it.effect(
        'runs a command by its key and by its id with the latest message, and lists the handled ones alone, the last run first',
        Effect.fnUntraced(function* () {
            const { root, provide, press } = yield* headlessApp(OpenTuiPlay.make(Editor, {}), STAGE);
            yield* press('ctrl+s');
            yield* press('ctrl+s');
            assert.isTrue(yield* provide(TuiCommands.run('draft/save')));
            assert.isFalse(yield* provide(TuiCommands.run('draft/publish')));
            assert.deepStrictEqual(root.root.emitted, [2, 4, 8]);
            yield* press('delete');
            assert.deepStrictEqual(yield* provide(listed), [
                { id: 'draft/remove', title: 'Remove entry', keys: 'ctrl+d, delete', enabled: true, checked: false, reachable: true },
                { id: 'draft/save', title: 'Save draft', keys: 'ctrl+s', enabled: true, checked: false, reachable: true },
            ]);
        }),
    );

    it.effect(
        'keeps the key of a disabled command from the binding beneath it',
        Effect.fnUntraced(function* () {
            const { root, provide, press } = yield* headlessApp(OpenTuiPlay.make(Editor, { busy: true }), STAGE);
            yield* press('ctrl+s');
            assert.isFalse(yield* provide(TuiCommands.run('draft/save')));
            assert.deepStrictEqual(root.root.emitted, []);
        }),
    );

    it.effect(
        'moves a command to the keys a user gives its id',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* headlessApp(OpenTuiPlay.make(Editor, {}), { ...STAGE, leader: { trigger: 'ctrl+x' }, bindings: { 'draft/save': ['<leader>s', 'f2'] } });
            yield* press('ctrl+x');
            yield* press('s');
            yield* press('f2');
            yield* press('ctrl+s');
            assert.deepStrictEqual(root.root.emitted, [2, 4, 'beneath']);
        }),
    );

    it.effect(
        'refuses a command beneath an open dialog and offers it again once the dialog closes',
        Effect.fnUntraced(function* () {
            const { root, provide, press } = yield* headlessApp(OpenTuiPlay.make(Editor, {}), STAGE);
            const answer = yield* provide(TuiQuestion.ask({ description: 'Wait', answers: [{ label: 'Go on', value: true }] }).pipe(Effect.forkChild({ startImmediately: true })));
            assert.isFalse(yield* provide(TuiCommands.run('draft/save')));
            assert.deepStrictEqual(
                (yield* provide(listed)).map(({ reachable }) => reachable),
                [false, false],
            );
            yield* press('return');
            assert.isTrue(yield* Fiber.join(answer));
            assert.isTrue(yield* provide(TuiCommands.run('draft/save')));
            assert.deepStrictEqual(root.root.emitted, [2]);
        }),
    );

    it.effect(
        'runs an effect of the application once while it lasts, and follows the state an atom gives it',
        Effect.fnUntraced(function* () {
            const { root, provide, press } = yield* headlessApp(OpenTuiPlay.make(Editor, {}), STAGE);
            const starts = MutableRef.make(0);
            const release = yield* Deferred.make<void>();
            const state = Atom.make({ title: 'Publish', enabled: true, checked: false }).pipe(Atom.keepAlive);
            yield* provide(Layer.build(Draft.layer({ publish: { state, run: Effect.sync(() => MutableRef.increment(starts)).pipe(Effect.andThen(Deferred.await(release))) } })));
            const run = provide(TuiCommands.run('draft/publish'));
            assert.deepStrictEqual([yield* run, yield* run, MutableRef.get(starts)], [true, true, 1]);
            yield* Deferred.succeed(release, undefined);
            yield* provide(AtomRegistry.AtomRegistry.useSync((registry) => registry.set(state, { title: 'Published', enabled: false, checked: true })));
            yield* Effect.yieldNow;
            yield* press('ctrl+s');
            yield* root.expect(Locator.text('count:2')).toExist();
            assert.isFalse(yield* run);
            assert.deepStrictEqual(
                (yield* provide(listed)).find(({ id }) => id === 'draft/publish'),
                { id: 'draft/publish', title: 'Published', keys: undefined, enabled: false, checked: true, reachable: true },
            );
        }),
    );
});
