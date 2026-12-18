import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { createTestKeymap } from '@opentui/keymap/testing';
import { TuiHarness } from '@rasm/tui/harness';
import { KeyMap } from '@rasm/tui/keymap';
import { Array, Chunk, Context, Effect, Function, Layer, MutableRef, Option, Schema, String } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Locator } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STAGE = { width: 60, height: 18 };

// --- [MODELS] --------------------------------------------------------------------------

const Counter = OpenTui.component({ name: 'KeyCounter', model: Schema.Int, message: Schema.Int }).make({ init: () => 0, update: (_, value) => value, subscriptions: ({ model }) => [KeyMap.subscribe([{ on: 'next', desc: 'Advance', message: model + 1 }])], view: (h, count) => h.text(`Count: ${count}`) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const setup = Effect.fnUntraced(function* () {
    const context = yield* Layer.build(AtomRegistry.layer);
    const registry = Context.get(context, AtomRegistry.AtomRegistry);
    const { keymap, host } = yield* Effect.acquireRelease(
        Effect.sync(() => createTestKeymap({ defaultKeys: true, metadata: { primaryModifier: 'ctrl' } })),
        (opened) => Effect.sync(() => opened.cleanup()),
    );
    const typing = Atom.make(false);
    const keys = yield* KeyMap.make({ keymap, typing: { get: () => registry.get(typing), subscribe: (change) => registry.subscribe(typing, change) } }).pipe(Effect.provideContext(context));
    const fired = MutableRef.make(Chunk.empty<string>());
    return {
        keys,
        host,
        registry,
        typing,
        record: (name: string) => () => {
            MutableRef.update(fired, Chunk.append(name));
            return true;
        },
        calls: () => fired.pipe(MutableRef.get, Chunk.toReadonlyArray),
        register: (layer: Parameters<typeof keys.register>[0]) =>
            Effect.acquireRelease(
                Effect.sync(() => keys.register(layer)),
                (detach) => Effect.sync(detach),
            ),
    };
});

const binding = (key: string, run: () => boolean, desc?: string) => ({ keys: [key], desc, command: Option.none(), run });

// --- [TESTS] ---------------------------------------------------------------------------

describe(KeyMap, () => {
    it('starts from the first item when the current one is missing, along the steps it is given', () => {
        assert.deepStrictEqual(KeyMap.traverse(['left', 'center', 'right'], 'missing', { to: String.toUpperCase, desc: (pane) => `Focus ${pane}`, along: ['right', 'left'] }), [
            { on: 'right', message: 'CENTER', desc: 'Focus center' },
            { on: 'left', message: 'RIGHT', desc: 'Focus right' },
        ]);
    });

    it.prop('wraps to both neighbours at any position of any order', { count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 12 })), position: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 11 })) }, ({ count, position }) => {
        assert.deepStrictEqual(KeyMap.traverse(Array.makeBy(count, Function.identity), position % count, { to: (target) => target }), [
            { on: 'next', message: (position + 1) % count, desc: undefined },
            { on: 'previous', message: (position + count * 12 - 1) % count, desc: undefined },
        ]);
    });

    it.effect(
        'sends the latest message of a subscription on the keys an action is given',
        Effect.fnUntraced(function* () {
            const play = yield* TuiHarness.play(Counter, {}, { ...STAGE, actions: { next: ['ctrl+n'] } });
            yield* play.root.expect(Locator.text('Count: 0')).toExist();
            yield* play.press('ctrl+n');
            yield* play.root.expect(Locator.text('Count: 1')).toExist();
            yield* play.press('ctrl+n');
            yield* play.root.expect(Locator.text('Count: 2')).toExist();
        }),
    );

    it.effect(
        'leaves printable keys and chords to an editor while typing, and keeps modified and control keys',
        Effect.fnUntraced(function* () {
            const { host, register, registry, typing, record, calls } = yield* setup();
            yield* register({ scope: Option.none(), priority: 'default', rows: [binding('a', record('a')), binding('space', record('space')), binding('gg', record('gg')), binding('ctrl+b', record('ctrl+b')), binding('escape', record('escape'))] });
            assert.isTrue(host.press('a').defaultPrevented);
            assert.isTrue(host.press('space').defaultPrevented);
            registry.set(typing, true);
            assert.isFalse(host.press('a').defaultPrevented);
            assert.isFalse(host.press('space').defaultPrevented);
            assert.isFalse(host.press('g').defaultPrevented);
            assert.isFalse(host.press('g').defaultPrevented);
            assert.isTrue(host.press('b', { ctrl: true }).defaultPrevented);
            assert.isTrue(host.press('escape').defaultPrevented);
            registry.set(typing, false);
            assert.isTrue(host.press('a').defaultPrevented);
            assert.isTrue(host.press('g').defaultPrevented);
            assert.isTrue(host.press('g').defaultPrevented);
            assert.deepStrictEqual(calls(), ['a', 'space', 'ctrl+b', 'escape', 'a', 'gg']);
        }),
    );

    it.effect(
        'keeps every key from the layers beneath a modal until it closes',
        Effect.fnUntraced(function* () {
            const { host, keys, register, record, calls } = yield* setup();
            yield* register({ scope: Option.none(), priority: 'default', rows: [binding('r', record('root'))] });
            yield* register({ scope: Option.some(7), priority: 'default', rows: [binding('l', record('lower'))] });
            yield* register({ scope: Option.some(31), priority: 'default', rows: [binding('m', record('modal'))] });
            yield* register({ scope: Option.some(53), priority: 'default', rows: [binding('u', record('upper'))] });
            keys.scopes([
                { scope: 7, blocks: false },
                { scope: 31, blocks: true },
                { scope: 53, blocks: false },
            ]);
            assert.deepStrictEqual([Option.none(), Option.some(7), Option.some(31), Option.some(53), Option.some(99)].map(keys.live), [false, false, true, true, false]);
            assert.isTrue(host.press('r').defaultPrevented);
            assert.isTrue(host.press('l').defaultPrevented);
            assert.isTrue(host.press('z').defaultPrevented);
            assert.isTrue(host.press('m').defaultPrevented);
            assert.isTrue(host.press('u').defaultPrevented);
            assert.deepStrictEqual(calls(), ['modal', 'upper']);
            keys.scopes([{ scope: 7, blocks: false }]);
            assert.isFalse(host.press('z').defaultPrevented);
            host.press('r');
            host.press('l');
            assert.deepStrictEqual(calls(), ['modal', 'upper', 'root', 'lower']);
        }),
    );

    it.effect(
        'runs the binding of the highest priority, and the next one once it detaches',
        Effect.fnUntraced(function* () {
            const { host, register, record, calls } = yield* setup();
            yield* register({ scope: Option.none(), priority: 'fallback', rows: [binding('x', record('fallback'))] });
            yield* register({ scope: Option.none(), priority: 'default', rows: [binding('x', record('default'))] });
            const detached = yield* register({ scope: Option.none(), priority: 'override', rows: [binding('x', record('override'))] });
            host.press('x');
            assert.deepStrictEqual(calls(), ['override']);
            detached();
            host.press('x');
            assert.deepStrictEqual(calls(), ['override', 'default']);
        }),
    );

    it.effect(
        'labels a prefix with every action behind it, leaves undescribed keys out, and drops the prefix on Escape',
        Effect.fnUntraced(function* () {
            const { host, register, registry, record, calls } = yield* setup();
            yield* register({ scope: Option.none(), priority: 'default', rows: [binding('ctrl+k ctrl+s', record('save'), 'Save'), binding('ctrl+k ctrl+o', record('open'), 'Open'), binding('ctrl+k ctrl+d', record('duplicate'), 'Save'), binding('q', record('quiet'))] });
            yield* register({ scope: Option.none(), priority: 'fallback', rows: [binding('ctrl+k ctrl+s', record('shadowed'), 'Shadowed')] });
            const idle = { active: [{ keys: 'ctrl+k', label: 'Save/Open', continues: true }], pending: [] };
            assert.deepStrictEqual(registry.get(KeyMap.hints), idle);
            host.press('k', { ctrl: true });
            const { active, pending } = registry.get(KeyMap.hints);
            assert.deepStrictEqual(pending, ['ctrl+k']);
            assert.sameDeepMembers(
                [...active],
                [
                    { keys: 'ctrl+s', label: 'Save', continues: false },
                    { keys: 'ctrl+o', label: 'Open', continues: false },
                    { keys: 'ctrl+d', label: 'Save', continues: false },
                ],
            );
            host.press('escape');
            assert.deepStrictEqual(registry.get(KeyMap.hints), idle);
            host.press('s', { ctrl: true });
            assert.deepStrictEqual(calls(), []);
            host.press('k', { ctrl: true });
            host.press('s', { ctrl: true });
            assert.deepStrictEqual(calls(), ['save']);
            assert.deepStrictEqual(registry.get(KeyMap.hints), idle);
        }),
    );

    it.effect(
        'lists each command of the live scope once, as its highest layer states it, and runs the enabled ones alone',
        Effect.fnUntraced(function* () {
            const { keys, register, record, calls } = yield* setup();
            yield* register({ scope: Option.none(), priority: 'default', rows: [{ keys: ['r'], command: Option.some({ id: 'root', title: 'Root action' }), run: record('root') }] });
            yield* register({
                scope: Option.some(9),
                priority: 'default',
                rows: [
                    { keys: [], command: Option.some({ id: 'save', title: 'Save file', category: 'File' }), run: record('save') },
                    { keys: ['d'], command: Option.some({ id: 'delete', title: 'Delete file', enabled: false }), run: record('delete') },
                ],
            });
            yield* register({ scope: Option.some(9), priority: 'fallback', rows: [{ keys: ['ctrl+s'], command: Option.some({ id: 'save', title: 'Save everywhere' }), run: record('save everywhere') }] });
            keys.scopes([{ scope: 9, blocks: true }]);
            assert.sameDeepMembers(
                [...keys.commands()],
                [
                    { id: 'save', title: 'Save file', category: 'File', keys: 'ctrl+s', enabled: true },
                    { id: 'delete', title: 'Delete file', keys: 'd', enabled: false },
                ],
            );
            assert.isTrue(keys.run('save'));
            assert.isFalse(keys.run('delete'));
            assert.isFalse(keys.run('root'));
            assert.isFalse(keys.run('unknown'));
            assert.deepStrictEqual(calls(), ['save']);
        }),
    );
});
