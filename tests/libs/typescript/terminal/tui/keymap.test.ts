import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { createTestKeymap } from '@opentui/keymap/testing';
import { TuiKeymap } from '@rasm/tui/keymap';
import { Array, Chunk, Context, Effect, Formatter, Function, Layer, MutableRef, Schema, String } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { TestConsole } from 'effect/testing';
import { Locator } from 'effect/ui/testing';
import { headlessApp } from '#/headless-app';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 60, height: 18 };

const Counter = OpenTui.component({ name: 'KeyCounter', model: Schema.Int, message: Schema.Int }).make({ init: () => 0, update: (_, value) => value, subscriptions: ({ model }) => [TuiKeymap.subscribe([{ on: 'next', title: 'Advance', message: model + 1 }])], view: (h, count) => h.text(`Count: ${count}`) });

const setup = Effect.fnUntraced(function* (options: Pick<Parameters<typeof TuiKeymap.make>[0], 'bindings' | 'leader'> = {}) {
    const context = yield* Layer.build(AtomRegistry.layer);
    const registry = Context.get(context, AtomRegistry.AtomRegistry);
    const { keymap, host } = yield* Effect.acquireRelease(
        Effect.sync(() => createTestKeymap({ defaultKeys: true, metadata: { primaryModifier: 'ctrl' } })),
        (opened) => Effect.sync(() => opened.cleanup()),
    );
    const keys = yield* TuiKeymap.make({ ...options, keymap }).pipe(Effect.provideContext(context));
    const fired = MutableRef.make(Chunk.empty<string>());
    return {
        keys,
        host,
        registry,
        record: (name: string) => () => {
            MutableRef.update(fired, Chunk.append(name));
            return true;
        },
        calls: () => fired.pipe(MutableRef.get, Chunk.toReadonlyArray),
        register: (scope: number, shortcuts: Parameters<typeof keys.register>[0]['shortcuts'], priority?: Parameters<typeof keys.register>[0]['priority']) =>
            Effect.acquireRelease(
                Effect.sync(() => keys.register({ scope, priority, shortcuts })),
                (detach) => Effect.sync(detach),
            ),
    };
});

const binding = (key: string, run: () => boolean, title?: string) => ({ on: { key }, title, run });

// --- [TESTS] ---------------------------------------------------------------------------

describe('TuiKeymap', () => {
    it('starts from the first item when the current one is missing, along the steps it is given', () => {
        assert.deepStrictEqual(TuiKeymap.traverse(['left', 'center', 'right'], 'missing', { to: String.toUpperCase, title: (pane) => `Focus ${pane}`, along: ['right', 'left'] }), [
            { on: 'right', message: 'LEFT', title: 'Focus left' },
            { on: 'left', message: 'RIGHT', title: 'Focus right' },
        ]);
    });

    it.prop('wraps to both neighbours at any position of any order', { count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 12 })), position: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 11 })) }, ({ count, position }) => {
        assert.deepStrictEqual(TuiKeymap.traverse(Array.makeBy(count, Function.identity), position % count, { to: (target) => target }), [
            { on: 'next', message: ((position % count) + 1) % count, title: undefined },
            { on: 'previous', message: ((position % count) + count - 1) % count, title: undefined },
        ]);
    });

    it.effect(
        'sends the latest message of a subscription on the keys an action is given',
        Effect.fnUntraced(function* () {
            const play = yield* headlessApp(OpenTuiPlay.make(Counter, {}), { ...STAGE, bindings: { next: 'ctrl+n' } });
            yield* play.root.expect(Locator.text('Count: 0')).toExist();
            yield* play.press('ctrl+n');
            yield* play.root.expect(Locator.text('Count: 1')).toExist();
            yield* play.press('ctrl+n');
            yield* play.root.expect(Locator.text('Count: 2')).toExist();
        }),
    );

    it.effect(
        'takes the keys a user gives an action, and none where the user turns it off',
        Effect.fnUntraced(function* () {
            const { keys, host, register, record, calls } = yield* setup({ leader: { trigger: 'ctrl+x' }, bindings: { accept: ['<leader>s', 'f2'], toggle: false } });
            yield* register(0, [
                { on: 'accept', run: record('accept') },
                { on: 'toggle', run: record('toggle') },
            ]);
            host.press('return');
            host.press('space');
            assert.deepStrictEqual(calls(), []);
            host.press('x', { ctrl: true });
            host.press('s');
            host.press('f2');
            assert.deepStrictEqual(calls(), ['accept', 'accept']);
            assert.strictEqual(keys.format('accept'), 'ctrl+x s, f2');
        }),
    );

    it.effect(
        'logs a key it cannot read and keeps the others',
        Effect.fnUntraced(function* () {
            const { host, register, record, calls } = yield* setup({ bindings: { accept: ['<unknown>s', 'f2'] } });
            yield* register(0, [{ on: 'accept', run: record('accept') }]);
            host.press('f2');
            yield* Effect.yieldNow;
            assert.deepStrictEqual(calls(), ['accept']);
            assert.include(Formatter.format(yield* TestConsole.logLines), '<unknown>');
        }),
    );

    it.effect(
        'leaves printable keys and chords to an editor while typing, and keeps modified and control keys',
        Effect.fnUntraced(function* () {
            const { host, register, registry, record, calls } = yield* setup();
            yield* register(0, [binding('a', record('a')), binding('space', record('space')), binding('gg', record('gg')), binding('ctrl+b', record('ctrl+b')), binding('escape', record('escape'))]);
            assert.isTrue(host.press('a').defaultPrevented);
            assert.isTrue(host.press('space').defaultPrevented);
            registry.set(TuiKeymap.typing, true);
            assert.isFalse(host.press('a').defaultPrevented);
            assert.isFalse(host.press('space').defaultPrevented);
            assert.isFalse(host.press('g').defaultPrevented);
            assert.isFalse(host.press('g').defaultPrevented);
            assert.isTrue(host.press('b', { ctrl: true }).defaultPrevented);
            assert.isTrue(host.press('escape').defaultPrevented);
            registry.set(TuiKeymap.typing, false);
            assert.isTrue(host.press('a').defaultPrevented);
            assert.isTrue(host.press('g').defaultPrevented);
            assert.isTrue(host.press('g').defaultPrevented);
            assert.deepStrictEqual(calls(), ['a', 'space', 'ctrl+b', 'escape', 'a', 'gg']);
        }),
    );

    it.effect(
        'runs the highest priority of the topmost scope, and the next one once it detaches',
        Effect.fnUntraced(function* () {
            const { host, register, record, calls } = yield* setup();
            const above = yield* register(4, [binding('x', record('fallback above'))], 'fallback');
            const detached = yield* register(0, [binding('x', record('override'))], 'override');
            yield* register(0, [binding('x', record('default'))]);
            yield* register(Infinity, [binding('x', record('notification'))], 'fallback');
            host.press('x');
            above();
            host.press('x');
            detached();
            host.press('x');
            assert.deepStrictEqual(calls(), ['fallback above', 'override', 'default']);
        }),
    );

    it.effect(
        'titles a prefix with every action behind it, leaves untitled keys out, and steps back on Backspace and Escape',
        Effect.fnUntraced(function* () {
            const { host, register, registry, record, calls } = yield* setup();
            yield* register(0, [binding('ctrl+k ctrl+s', record('save'), 'Save'), binding('ctrl+k ctrl+o', record('open'), 'Open'), binding('ctrl+k ctrl+d', record('duplicate'), 'Save'), binding('q', record('quiet'))]);
            yield* register(0, [binding('ctrl+k ctrl+s', record('shadowed'), 'Shadowed')], 'fallback');
            const idle = { active: [{ keys: 'ctrl+k', title: 'Save/Open', continues: true }], pending: '' };
            assert.deepStrictEqual(registry.get(TuiKeymap.hints), idle);
            host.press('k', { ctrl: true });
            const { active, pending } = registry.get(TuiKeymap.hints);
            assert.strictEqual(pending, 'ctrl+k');
            assert.sameDeepMembers(
                [...active],
                [
                    { keys: 'ctrl+s', title: 'Save', continues: false },
                    { keys: 'ctrl+o', title: 'Open', continues: false },
                    { keys: 'ctrl+d', title: 'Save', continues: false },
                ],
            );
            host.press('escape');
            assert.deepStrictEqual(registry.get(TuiKeymap.hints), idle);
            host.press('k', { ctrl: true });
            host.press('backspace');
            assert.deepStrictEqual(registry.get(TuiKeymap.hints), idle);
            host.press('s', { ctrl: true });
            assert.deepStrictEqual(calls(), []);
            host.press('k', { ctrl: true });
            host.press('s', { ctrl: true });
            assert.deepStrictEqual(calls(), ['save']);
            assert.deepStrictEqual(registry.get(TuiKeymap.hints), idle);
        }),
    );
});
