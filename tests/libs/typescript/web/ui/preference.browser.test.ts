import { assert, expect, it } from '@effect/vitest';
import { Preference } from '@rasm/web-ui/preference';
import { Effect, Option, Schema } from 'effect';
import { KeyValueStore } from 'effect/persistence';
import { AtomRegistry } from 'effect/reactivity';

// --- [VALUES] --------------------------------------------------------------------------

const Folded = Preference.of('Folded', { schema: Schema.Boolean, initial: false });
const Note = Preference.of('Note', { schema: Schema.String, initial: '' });
const Width = Preference.of('Width', { schema: Schema.Finite, initial: 240 });

// --- [TYPES] ---------------------------------------------------------------------------

const Sizes = Schema.Struct({ files: Schema.Finite, outline: Schema.Finite });

// --- [FIXTURES] ------------------------------------------------------------------------

const localStore = KeyValueStore.layerStorage(() => localStorage);

const forgetCookies = Effect.addFinalizer(() =>
    Effect.sync(() => {
        ['Width', 'Folded', 'Note', 'Sizes'].forEach((name) => {
            document.cookie = `${name}=; path=/; max-age=0`;
        });
    }),
);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'answers the first read of a visit with what the last one chose, and writes nothing until a choice is made',
    Effect.fnUntraced(function* () {
        yield* forgetCookies;
        AtomRegistry.make().set(Width.atom, () => 312);
        const visit = AtomRegistry.make();
        const read = [visit.get(Width.atom), visit.get(Folded.atom)];
        const hasCookie = document.cookie.includes('Folded');
        visit.set(Folded.atom, () => true);
        const next = AtomRegistry.make();
        assert.deepStrictEqual({ read, hasCookie }, { read: [312, false], hasCookie: false });
        assert.deepStrictEqual([next.get(Width.atom), next.get(Folded.atom)], [312, true]);
    }),
);

it.effect(
    'keeps a choice for the visit where the browser refuses to store it, and tells the page until one is stored again',
    Effect.fnUntraced(function* () {
        yield* forgetCookies;
        const visit = AtomRegistry.make();
        const readWriteError = () => Option.map(visit.get(Preference.writeError.atom), ({ reason, subject }) => [reason._tag, subject]);
        const long = 'n'.repeat(5000);
        visit.set(Note.atom, () => long);

        assert.strictEqual(visit.get(Note.atom), long);
        assert.deepStrictEqual(readWriteError(), Option.some(['Rejected', 'Note']));

        visit.set(Note.atom, () => 'short');
        assert.deepStrictEqual(readWriteError(), Option.none());
    }),
);

it.live(
    'keeps a refused choice, and says so, while the windows of the page hear of it and another choice is stored',
    Effect.fnUntraced(function* () {
        yield* forgetCookies;
        const { atom } = Preference.of('Note', { schema: Schema.String, initial: '', sync: true });
        const visit = AtomRegistry.make();
        visit.mount(atom);
        const long = 'n'.repeat(5000);
        visit.set(atom, () => 'short');
        visit.set(atom, () => long);
        yield* Effect.sleep('100 millis');
        assert.strictEqual(visit.get(atom), long);
        visit.set(Width.atom, () => 312);

        assert.deepStrictEqual([visit.get(atom), visit.get(Width.atom), Option.map(visit.get(Preference.writeError.atom), ({ subject }) => subject)], [long, 312, Option.some('Note')]);
    }),
);

it.live.each([
    { storage: 'a cookie', store: undefined },
    { storage: 'a store', store: localStore },
])(
    'adds what two windows change at once in $storage, and shows both in each',
    Effect.fnUntraced(function* ({ store }) {
        yield* forgetCookies;
        yield* Effect.addFinalizer(() => Effect.sync(() => localStorage.clear()));
        const openWindow = () => {
            const registry = AtomRegistry.make();
            const { atom } = Preference.of('Sizes', { schema: Sizes, initial: { files: 1, outline: 1 }, sync: true, ...(store !== undefined && { store }) });
            registry.mount(atom);
            return { set: (step: Parameters<typeof registry.set<typeof Sizes.Type, (current: typeof Sizes.Type) => typeof Sizes.Type>>[1]) => registry.set(atom, step), read: () => registry.get(atom) };
        };
        const first = openWindow();
        const second = openWindow();
        first.set((current) => ({ ...current, files: 2 }));
        second.set((current) => ({ ...current, outline: 3 }));

        yield* Effect.promise(() => expect.poll(() => [first.read(), second.read(), openWindow().read()]).toStrictEqual(Array.from({ length: 3 }, () => ({ files: 2, outline: 3 }))));
    }),
);

it.live(
    'leaves what another version stored alone, and says so',
    Effect.fnUntraced(function* () {
        yield* Effect.addFinalizer(() => Effect.sync(() => localStorage.clear()));
        const newer = '{"panes":["files","outline"]}';
        localStorage.setItem('Sizes', newer);
        const registry = AtomRegistry.make();
        const { atom } = Preference.of('Sizes', { schema: Sizes, initial: { files: 1, outline: 1 }, store: localStore });
        registry.mount(atom);
        registry.set(atom, (current) => ({ ...current, files: 2 }));

        yield* Effect.promise(() => expect.poll(() => Option.map(registry.get(Preference.writeError.atom), ({ reason }) => reason._tag)).toStrictEqual(Option.some('Unreadable')));
        assert.strictEqual(localStorage.getItem('Sizes'), newer);
    }),
);
