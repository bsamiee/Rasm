import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { createTestKeymap } from '@opentui/keymap/testing';
import { TuiHarness } from '@rasm/tui/harness';
import { KeyMap } from '@rasm/tui/keymap';
import { Effect, Layer, Option, Schema } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Locator } from 'effect/ui/testing';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const Stage = { width: 60, height: 18 };

// --- [MODELS] --------------------------------------------------------------------------

const Counter = OpenTui.component({ name: 'KeyCounter', model: Schema.Int, message: Schema.Int }).make({
    init: () => 0,
    update: (_, value) => value,
    subscriptions: ({ model }) => [KeyMap.subscribe([{ on: 'next', desc: 'Advance', message: model + 1 }])],
    view: (h, count) => h.text(`Count: ${count}`),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const setup = Effect.fnUntraced(function* () {
    const { keymap, host } = yield* Effect.acquireRelease(
        Effect.sync(() => createTestKeymap({ defaultKeys: true, metadata: { primaryModifier: 'ctrl' } })),
        (opened) => Effect.sync(() => opened.cleanup()),
    );
    const typing = Atom.make(false);
    const context = yield* Layer.build(AtomRegistry.AtomRegistry.useSync((registry) => KeyMap.layer({ keymap, typing: { get: () => registry.get(typing), subscribe: (change) => registry.subscribe(typing, change) } })).pipe(Layer.unwrap, Layer.provideMerge(AtomRegistry.layer)));
    const registry = yield* Effect.service(AtomRegistry.AtomRegistry).pipe(Effect.provideContext(context));
    const keys = yield* Effect.service(KeyMap).pipe(Effect.provideContext(context));
    return {
        keys,
        host,
        registry,
        typing,
        register: (layer: Parameters<typeof keys.register>[0]) =>
            Effect.acquireRelease(
                Effect.sync(() => keys.register(layer)),
                (detach) => Effect.sync(detach),
            ),
    };
});

const binding = (key: string, run: () => boolean, desc?: string) => ({ keys: [key], desc, command: Option.none(), run });

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/tui KeyMap', () => {
    it.each([
        { current: 'red', next: 'green', previous: 'blue' },
        { current: 'green', next: 'blue', previous: 'red' },
        { current: 'blue', next: 'red', previous: 'green' },
    ])('traverses cyclically from $current in both directions', ({ current, next, previous }) => {
        assert.deepStrictEqual(KeyMap.traverse(['red', 'green', 'blue'], current, { to: (value) => value, desc: (value) => `Focus ${value}` }), [
            { on: 'next', message: next, desc: `Focus ${next}` },
            { on: 'previous', message: previous, desc: `Focus ${previous}` },
        ]);
    });

    it('keeps a singleton traversal on the only available value in every directional action', () => {
        assert.deepStrictEqual(
            KeyMap.traverse(['only'], 'only', { to: (value) => value, along: ['up', 'down', 'left', 'right'] }).map(({ on, message }) => [on, message]),
            [
                ['up', 'only'],
                ['down', 'only'],
                ['left', 'only'],
                ['right', 'only'],
            ],
        );
    });

    it.effect(
        'dispatches action overrides through a live subscription, using its latest message after each update',
        Effect.fnUntraced(function* () {
            const play = yield* TuiHarness.play(Counter, {}, { ...Stage, actions: { next: ['ctrl+n'] } });
            yield* play.root.expect(Locator.text('Count: 0')).toExist();
            yield* play.press('ctrl+n');
            yield* play.root.expect(Locator.text('Count: 1')).toExist();
            yield* play.press('ctrl+n');
            yield* play.root.expect(Locator.text('Count: 2')).toExist();
        }),
    );

    it.effect(
        'suppresses printable and space commands while typing without suppressing modified or nonprinting actions',
        Effect.fnUntraced(function* () {
            const { host, keys, register, registry, typing } = yield* setup();
            const printable = vi.fn<() => boolean>(() => true);
            const space = vi.fn<() => boolean>(() => true);
            const modified = vi.fn<() => boolean>(() => true);
            const escape = vi.fn<() => boolean>(() => true);
            yield* register({
                scope: Option.none(),
                priority: 'default',
                rows: [binding('a', printable), binding('space', space), binding('ctrl+b', modified), binding('escape', escape)],
            });
            assert.isTrue(host.press('a').defaultPrevented);
            assert.isTrue(host.press('space').defaultPrevented);
            registry.set(typing, true);
            assert.isFalse(host.press('a').defaultPrevented);
            assert.isFalse(host.press('space').defaultPrevented);
            assert.isTrue(host.press('b', { ctrl: true }).defaultPrevented);
            assert.isTrue(host.press('escape').defaultPrevented);
            assert.strictEqual(printable.mock.calls.length, 1);
            assert.strictEqual(space.mock.calls.length, 1);
            assert.strictEqual(modified.mock.calls.length, 1);
            assert.strictEqual(escape.mock.calls.length, 1);
            registry.set(typing, false);
            assert.isTrue(host.press('a').defaultPrevented);
            assert.strictEqual(printable.mock.calls.length, 2);
            assert.isTrue(keys.live(Option.none()));
        }),
    );

    it.effect(
        'blocks lower layers at the topmost modal but allows layers above it; release restores root dispatch',
        Effect.fnUntraced(function* () {
            const { host, keys, register } = yield* setup();
            const root = vi.fn<() => boolean>(() => true);
            const lower = vi.fn<() => boolean>(() => true);
            const modal = vi.fn<() => boolean>(() => true);
            const upper = vi.fn<() => boolean>(() => true);
            yield* register({ scope: Option.none(), priority: 'default', rows: [binding('r', root)] });
            yield* register({ scope: Option.some(7), priority: 'default', rows: [binding('l', lower)] });
            yield* register({ scope: Option.some(31), priority: 'default', rows: [binding('m', modal)] });
            yield* register({ scope: Option.some(53), priority: 'default', rows: [binding('u', upper)] });
            keys.scopes([
                { scope: 7, blocks: false },
                { scope: 31, blocks: true },
                { scope: 53, blocks: false },
            ]);
            assert.deepStrictEqual([Option.none(), Option.some(7), Option.some(31), Option.some(53)].map(keys.live), [false, false, true, true]);
            assert.isTrue(host.press('r').defaultPrevented);
            assert.isTrue(host.press('l').defaultPrevented);
            assert.isTrue(host.press('m').defaultPrevented);
            assert.isTrue(host.press('u').defaultPrevented);
            assert.deepStrictEqual(
                [root, lower, modal, upper].map((run) => run.mock.calls.length),
                [0, 0, 1, 1],
            );
            keys.scopes([{ scope: 7, blocks: false }]);
            host.press('r');
            host.press('l');
            assert.deepStrictEqual(
                [root, lower, modal, upper].map((run) => run.mock.calls.length),
                [1, 1, 1, 1],
            );
        }),
    );

    it.effect(
        'runs the highest-priority active binding and exposes the lower one after detaching it',
        Effect.fnUntraced(function* () {
            const { host, register } = yield* setup();
            const fallback = vi.fn<() => boolean>(() => true);
            const normal = vi.fn<() => boolean>(() => true);
            const override = vi.fn<() => boolean>(() => true);
            yield* register({ scope: Option.none(), priority: 'fallback', rows: [binding('x', fallback)] });
            yield* register({ scope: Option.none(), priority: 'default', rows: [binding('x', normal)] });
            const detached = yield* register({ scope: Option.none(), priority: 'override', rows: [binding('x', override)] });
            host.press('x');
            assert.deepStrictEqual(
                [fallback, normal, override].map((run) => run.mock.calls.length),
                [0, 0, 1],
            );
            detached();
            host.press('x');
            assert.deepStrictEqual(
                [fallback, normal, override].map((run) => run.mock.calls.length),
                [0, 1, 1],
            );
        }),
    );

    it.effect(
        'waits for a complete multi-stroke chord and Escape cancels only its pending sequence',
        Effect.fnUntraced(function* () {
            const { host, keys, register, registry } = yield* setup();
            const run = vi.fn<() => boolean>(() => true);
            yield* register({ scope: Option.none(), priority: 'default', rows: [binding('ctrl+k ctrl+s', run, 'Save sheet')] });
            const first = keys.display('ctrl+k');
            const second = keys.display('ctrl+s');
            assert.deepStrictEqual(registry.get(KeyMap.hints).pending, []);
            host.press('k', { ctrl: true });
            assert.deepStrictEqual(registry.get(KeyMap.hints).pending, [first]);
            assert.deepStrictEqual(registry.get(KeyMap.hints).active, [{ keys: second, label: 'Save sheet', continues: false }]);
            assert.strictEqual(run.mock.calls.length, 0);
            host.press('escape');
            assert.deepStrictEqual(registry.get(KeyMap.hints).pending, []);
            host.press('s', { ctrl: true });
            assert.strictEqual(run.mock.calls.length, 0);
            host.press('k', { ctrl: true });
            host.press('s', { ctrl: true });
            assert.strictEqual(run.mock.calls.length, 1);
            assert.deepStrictEqual(registry.get(KeyMap.hints).pending, []);
        }),
    );

    it.effect(
        'expands the terminal primary modifier throughout a multi-stroke chord',
        Effect.fnUntraced(function* () {
            const { host, register } = yield* setup();
            const run = vi.fn<() => boolean>(() => true);
            yield* register({ scope: Option.none(), priority: 'default', rows: [binding('mod+k mod+s', run)] });
            host.press('k', { ctrl: true });
            assert.strictEqual(run.mock.calls.length, 0);
            host.press('s', { ctrl: true });
            assert.strictEqual(run.mock.calls.length, 1);
        }),
    );

    it.effect(
        'publishes active command metadata with disabled and unbound commands, never exposes blocked scopes or runs disabled commands',
        Effect.fnUntraced(function* () {
            const { keys, register } = yield* setup();
            const enabled = vi.fn<() => boolean>(() => true);
            const disabled = vi.fn<() => boolean>(() => true);
            const hidden = vi.fn<() => boolean>(() => true);
            yield* register({
                scope: Option.none(),
                priority: 'default',
                rows: [{ keys: ['r'], command: Option.some({ id: 'root', title: 'Root action' }), run: hidden }],
            });
            yield* register({
                scope: Option.some(9),
                priority: 'default',
                rows: [
                    { keys: [], command: Option.some({ id: 'save', title: 'Save file', category: 'File' }), run: enabled },
                    { keys: ['d'], command: Option.some({ id: 'delete', title: 'Delete file', enabled: false }), run: disabled },
                ],
            });
            keys.scopes([{ scope: 9, blocks: true }]);
            assert.sameDeepMembers(
                [...keys.commands()],
                [
                    { id: 'save', title: 'Save file', category: 'File', enabled: true },
                    { id: 'delete', title: 'Delete file', keys: keys.display('d'), enabled: false },
                ],
            );
            assert.isTrue(keys.run('save'));
            assert.isFalse(keys.run('delete'));
            assert.isFalse(keys.run('root'));
            assert.deepStrictEqual(
                [enabled, disabled, hidden].map((run) => run.mock.calls.length),
                [1, 0, 0],
            );
        }),
    );
});
