import { inspect } from 'node:util';
import { assert, layer } from '@effect/vitest';
import { assertFalse, assertNone, assertSome, assertTrue } from '@effect/vitest/utils';
import { Shell } from '@rasm/shell/shell';
import { Array, Effect, Formatter, Layer, Option, Redactable, Redacted, Schema, Struct } from 'effect';
import { InstalledDialects } from '#/installed-dialects';
import { RealShell } from '#/real-shell';

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.effectContext(InstalledDialects.open), { excludeTestServices: true })('script', (it) => {
    it.effect(
        'executes redacted holes with their secrets while every display, serialization, and argv view hides them',
        Effect.fnUntraced(function* () {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const secret = 'hunter2 "and" it\'s';
            const built = yield* shell.script(named.bash)`rec ${Redacted.make(secret)} "${Redacted.make(secret, { label: 'token' })}" ${['open', Redacted.make(secret)]} plain`;
            const [{ records }, json] = yield* Effect.all([realShell.run(built.argv()), Schema.encodeUnknownEffect(Schema.fromJsonString(Schema.Unknown))(built)]);
            const shown = [Formatter.format(built), built.pipe(Redactable.redact, Formatter.format), Formatter.format(built.argv()), json, inspect(built)];
            assertTrue(built.isRedacted);
            assertTrue(Redacted.isRedacted(built.argv()[2]));
            assert.deepStrictEqual(records.map(Struct.get('args')), [[secret, secret, 'open', secret, 'plain']]);
            assert.deepStrictEqual(
                shown.filter((text) => text.includes('hunter2')),
                [],
            );
            assert.strictEqual(built.toString(), 'rec <redacted> "<redacted:token>" open <redacted> plain');
        }),
    );

    it.effect(
        'keeps unredacted scripts plain in argv and forwards trailing operands to the real shell',
        Effect.fnUntraced(function* () {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const script = yield* shell.read('rec "$0" "$@"', { dialect: named.bash });
            const argv = script.argv('alpha', 'two words');
            const ran = yield* realShell.run(argv);
            assertFalse(script.isRedacted);
            assert.strictEqual(argv[2], 'rec "$0" "$@"');
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [[named.bash.binary, 'alpha', 'two words']]);
        }),
    );

    it.effect(
        'returns known text only for exact unredacted words',
        Effect.fnUntraced(function* () {
            const [shell, { named }] = yield* Effect.all([Shell, InstalledDialects]);
            const script = yield* shell.script(named.bash)`rec plain ${Redacted.make('secret')} *.txt "$$"`;
            const words = script.tree.nodes('Word').slice(1);
            assertSome(script.text(Option.getOrThrow(Array.get(words, 0))), 'plain');
            assertNone(script.text(Option.getOrThrow(Array.get(words, 1))));
            assertNone(script.text(Option.getOrThrow(Array.get(words, 2))));
            assertNone(script.text(Option.getOrThrow(Array.get(words, 3))));
        }),
    );
});
