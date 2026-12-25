import { assert, it } from '@effect/vitest';
import { Preference } from '@rasm/web-ui/preference';
import { Effect, Option, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';

// --- [FIXTURES] ------------------------------------------------------------------------

const Width = Preference.of('Width', { schema: Schema.Finite, initial: 240 });

const Folded = Preference.of('Folded', { schema: Schema.Boolean, initial: false });

const Note = Preference.of('Note', { schema: Schema.String, initial: '' });

const forgetCookies = Effect.addFinalizer(() =>
    Effect.sync(() => {
        ['Width', 'Folded', 'Note'].forEach((name) => {
            document.cookie = `${name}=; path=/; max-age=0`;
        });
    }),
);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'answers the first read of a visit with what the last one chose, and writes nothing until a choice is made',
    Effect.fnUntraced(function* () {
        yield* forgetCookies;
        AtomRegistry.make().set(Width.atom, 312);
        const visit = AtomRegistry.make();
        const read = [visit.get(Width.atom), visit.get(Folded.atom)];
        const written = document.cookie;
        visit.set(Folded.atom, true);
        const next = AtomRegistry.make();

        assert.deepStrictEqual({ read, written }, { read: [312, false], written: 'Width=312' });
        assert.deepStrictEqual([next.get(Width.atom), next.get(Folded.atom)], [312, true]);
    }),
);

it.effect(
    'keeps a choice for the visit where the browser refuses to store it, and tells the page until one is stored again',
    Effect.fnUntraced(function* () {
        yield* forgetCookies;
        const visit = AtomRegistry.make();
        const refused = () => Option.map(visit.get(Preference.refusal.atom), ({ reason, subject }) => [reason._tag, subject]);
        const long = 'n'.repeat(5000);
        visit.set(Note.atom, long);

        assert.strictEqual(visit.get(Note.atom), long);
        assert.deepStrictEqual(refused(), Option.some(['Refused', 'Note']));

        visit.set(Note.atom, 'short');
        assert.deepStrictEqual(refused(), Option.none());
    }),
);
