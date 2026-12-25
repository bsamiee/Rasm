import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { TuiCommands } from '@rasm/tui/commands';
import { TuiKeymap } from '@rasm/tui/keymap';
import { TuiOverlay } from '@rasm/tui/overlay';
import { TuiQuestion } from '@rasm/tui/overlays/question';
import { Deferred, Effect, Fiber, Formatter, Layer, MutableRef, Option, Predicate, Schema } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { TestConsole } from 'effect/testing';
import { Locator } from 'effect/ui/testing';
import { TestApp } from '#/test-app';

// --- [FIXTURES] ------------------------------------------------------------------------

const Draft = new TuiCommands({ prefix: 'draft', table: { save: { title: 'Save draft', shortcuts: ['ctrl+s'] }, remove: { title: 'Remove entry', group: 'Entries', shortcuts: ['ctrl+d', 'delete'] }, publish: { title: 'Publish' }, confirm: { title: 'Confirm', shortcuts: [{ action: 'accept' }] } } });

const Editor = OpenTui.component({ name: 'Editor', props: Schema.Struct({ busy: Schema.optional(Schema.Boolean) }), model: Schema.Int, message: Schema.Union([Schema.Int, Schema.Literals(['beneath', 'confirmed'])]), events: Schema.Union([Schema.Int, Schema.Literals(['beneath', 'confirmed'])]) }).make({
    init: () => 1,
    update: ($, message) => (Predicate.isString(message) ? $.emit(message) : $.set(message).emit(message)),
    subscriptions: ({ model, props }) => [TuiKeymap.subscribe([{ on: { key: 'ctrl+s' }, message: 'beneath' }], 'fallback'), Draft.handle({ save: { message: model * 2, enabled: props.busy !== true }, remove: { message: 0 }, confirm: { message: 'confirmed' } })],
    view: (h, count) => h.text(`count:${count}`),
});

const listCommands = AtomRegistry.AtomRegistry.useSync((registry) =>
    registry
        .get(TuiCommands.shared.atom)
        .filter(({ id }) => id.startsWith('draft/'))
        .map(({ id, title, keys, enabled, checked, reachable }) => ({ id, title, keys, enabled, checked, reachable })),
);

// --- [TESTS] ---------------------------------------------------------------------------

describe('TuiCommands', () => {
    it.effect(
        'runs a command by its key and by its id with the latest message, and lists the handled ones alone, the last run first',
        Effect.fnUntraced(function* () {
            const { root, provide, press } = yield* TestApp.headless(OpenTuiPlay.make(Editor, {}));
            yield* press('ctrl+s');
            yield* press('ctrl+s');
            assert.isTrue(yield* provide(TuiCommands.run('draft/save')));
            assert.isFalse(yield* provide(TuiCommands.run('draft/publish')));
            assert.deepStrictEqual(root.root.emitted, [2, 4, 8]);
            yield* press('delete');
            assert.deepStrictEqual(yield* provide(listCommands), [
                { id: 'draft/remove', title: 'Remove entry', keys: ['ctrl+d', 'delete'], enabled: true, checked: false, reachable: true },
                { id: 'draft/save', title: 'Save draft', keys: ['ctrl+s'], enabled: true, checked: false, reachable: true },
                { id: 'draft/confirm', title: 'Confirm', keys: ['enter'], enabled: true, checked: false, reachable: true },
            ]);
        }),
    );

    it.effect(
        'keeps the key of a disabled command from the binding beneath it, and its place in the list as if never pressed',
        Effect.fnUntraced(function* () {
            const { root, provide, press } = yield* TestApp.headless(OpenTuiPlay.make(Editor, { busy: true }));
            yield* press('ctrl+s');
            assert.isFalse(yield* provide(TuiCommands.run('draft/save')));
            yield* press('delete');
            yield* press('ctrl+s');
            assert.deepStrictEqual(
                (yield* provide(listCommands)).map(({ id }) => id),
                ['draft/remove', 'draft/save', 'draft/confirm'],
            );
            assert.deepStrictEqual(root.root.emitted, [0]);
        }),
    );

    it.effect(
        'moves a command to the keys a user gives its id, or the action it takes its keys from',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TestApp.headless(OpenTuiPlay.make(Editor, {}), { leader: { trigger: 'ctrl+x' }, bindings: { 'draft/save': ['<leader>s', 'f2'], accept: 'f3' } });
            yield* press('ctrl+x');
            yield* press('s');
            yield* press('f2');
            yield* press('ctrl+s');
            yield* press('f3');
            assert.deepStrictEqual(root.root.emitted, [2, 4, 'beneath', 'confirmed']);
        }),
    );

    it.effect(
        'refuses a command beneath an open dialog and offers it again once the dialog closes',
        Effect.fnUntraced(function* () {
            const { root, provide, press } = yield* TestApp.headless(OpenTuiPlay.make(Editor, {}));
            const answer = yield* provide(TuiQuestion.ask({ description: 'Wait', answers: [{ label: 'Go on', value: true }] }).pipe(Effect.forkChild({ startImmediately: true })));
            assert.isFalse(yield* provide(TuiCommands.run('draft/save')));
            assert.deepStrictEqual(
                (yield* provide(listCommands)).map(({ reachable }) => reachable),
                [false, false, false],
            );
            yield* press('return');
            assert.isTrue(yield* Fiber.join(answer));
            assert.isTrue(yield* provide(TuiCommands.run('draft/save')));
            assert.deepStrictEqual(root.root.emitted, [2]);
        }),
    );

    it.effect(
        'lists a command once where a page and a dialog above it both state it, and runs that of the dialog',
        Effect.fnUntraced(function* () {
            const { root, overlay, provide } = yield* TestApp.headless(OpenTuiPlay.make(Editor, {}));
            const answer = yield* provide(TuiOverlay.use(({ open }) => open({ content: Editor, props: {}, resolve: Option.some })).pipe(Effect.forkChild({ startImmediately: true })));
            yield* overlay.expect(Locator.text('count:1')).toExist();
            assert.deepStrictEqual(
                (yield* provide(listCommands)).map(({ id, reachable }) => [id, reachable]),
                [
                    ['draft/save', true],
                    ['draft/remove', true],
                    ['draft/confirm', true],
                ],
            );
            assert.isTrue(yield* provide(TuiCommands.run('draft/save')));
            assert.strictEqual(yield* Fiber.join(answer), 2);
            assert.deepStrictEqual(root.root.emitted, []);
        }),
    );

    it.effect(
        'runs an effect of the application once while it lasts, and follows the state an atom gives it',
        Effect.fnUntraced(function* () {
            const { root, provide, press } = yield* TestApp.headless(OpenTuiPlay.make(Editor, {}));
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
                (yield* provide(listCommands)).find(({ id }) => id === 'draft/publish'),
                { id: 'draft/publish', title: 'Published', keys: [], enabled: false, checked: true, reachable: true },
            );
        }),
    );

    it.effect(
        'logs what a command of the application crashed on, and runs it again',
        Effect.fnUntraced(function* () {
            const { provide } = yield* TestApp.headless(OpenTuiPlay.make(Editor, {}));
            const starts = MutableRef.make(0);
            yield* provide(Layer.build(Draft.layer({ publish: { run: Effect.sync(() => MutableRef.increment(starts)).pipe(Effect.andThen(Effect.die(new Error('no printer')))) } })));
            const run = provide(TuiCommands.run('draft/publish')).pipe(Effect.tap(Effect.yieldNow));
            assert.deepStrictEqual([yield* run, yield* run, MutableRef.get(starts)], [true, true, 2]);
            const logOutput = Formatter.format(yield* TestConsole.logLines);
            assert.include(logOutput, 'no printer');
            assert.include(logOutput, 'draft/publish');
        }),
    );
});
