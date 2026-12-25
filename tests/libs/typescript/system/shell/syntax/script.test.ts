import { inspect } from 'node:util';
import { assert, layer } from '@effect/vitest';
import { assertFalse, assertTrue } from '@effect/vitest/utils';
import { Shell } from '@rasm/shell/shell';
import { Array, Effect, Formatter, Option, Redactable, Redacted, Schema, Struct } from 'effect';
import { InstalledDialects } from '#/installed-dialects';
import { InstalledShell } from '#/installed-shell';

// --- [TESTS] ---------------------------------------------------------------------------

layer(InstalledDialects.layer, { excludeTestServices: true })('script', (it) => {
    it.effect(
        'executes redacted expressions with their secrets while every display, serialization, and argv view hides them',
        Effect.fnUntraced(function* () {
            const [shell, installedShell, { named }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const secret = 'hunter2 "and" it\'s';
            const built = yield* shell.script(named.bash)`rec ${Redacted.make(secret)} "${Redacted.make(secret, { label: 'token' })}" ${['open', Redacted.make(secret)]} plain`;
            const [{ records }, json] = yield* Effect.all([installedShell.run(built.argv()), Schema.encodeUnknownEffect(Schema.fromJsonString(Schema.Unknown))(built)]);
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
            const [shell, installedShell, { named }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const script = yield* shell.parse('rec "$0" "$@"', { dialect: named.bash });
            const argv = script.argv('alpha', 'two words');
            const ran = yield* installedShell.run(argv);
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
            assert.deepStrictEqual(
                script.tree.nodes('Word').map((word) => script.expand(word).text),
                [Option.some('rec'), Option.some('plain'), Option.none(), Option.none(), Option.none()],
            );
        }),
    );

    it.effect.each([
        { source: 'x="a b"; y() { x="$x c"; }; y; cd /; set -- p q; false', runs: true },
        { source: 'x=1; shift 5; (x=2; cd /; exit 4)', runs: true },
        { source: 'x=1; [ "$x" ] && exit 3', runs: false },
        { source: 'set -e; x=1; false; x=2', runs: false },
    ])(
        'states what $source leaves for the next command in bash',
        Effect.fnUntraced(function* ({ source, runs }) {
            const [shell, installedShell, { named }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const script = yield* shell.parse(source, { dialect: named.bash, cwd: installedShell.workspace });
            const [after, { records }] = yield* Effect.all([script.after, installedShell.run([named.bash.binary, '-c', `${source}\nrec "$?" "$x" "$PWD" "$#"`], {}, installedShell.workspace)]);
            const left = Option.map(after, (scope) => ['?', 'x', 'PWD', '#'].map((name) => scope.get(name).text));
            assert.deepStrictEqual([Array.fromOption(left), records.length], [records.map(({ args }) => args.map(Option.some)), runs ? 1 : 0]);
        }),
    );
});
