import { assert, it } from '@effect/vitest';
import { Appearance } from '@rasm/web-ui/appearance';
import { Effect } from 'effect';
import { KeyValueStore } from 'effect/persistence';
import { AtomRegistry } from 'effect/reactivity';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    [{ Appearance: '"dark"' }, 'dark'],
    [{ Appearance: 'dark' }, 'light dark'],
    [{ Appearance: '"sepia"' }, 'light dark'],
    [{}, 'light dark'],
])('decodes the appearance cookie %j into the initial preference', (cookies, preference) => {
    assert.strictEqual(Appearance.initial({ cookies })[1], preference);
});

it.effect(
    'parameterizes atom, initial, and Root via Appearance.fromStore',
    Effect.fnUntraced(function* () {
        const custom = Appearance.fromStore(KeyValueStore.layerMemory);
        assert.strictEqual(custom.initial('dark')[1], 'dark');
        assert.strictEqual(custom.initial()[1], 'light dark');
        assert.strictEqual(Appearance.fromCookies({ cookies: { Appearance: '"dark"' } }), 'dark');
        yield* Effect.gen(function* () {
            const registry = yield* AtomRegistry.AtomRegistry;
            assert.strictEqual(registry.get(custom.atom.atom), 'dark');
            registry.set(custom.atom.atom, 'light');
            assert.strictEqual(registry.get(custom.atom.atom), 'light');
        }).pipe(Effect.provide(AtomRegistry.layerOptions({ initialValues: [custom.initial('dark')] })));
    }),
);
