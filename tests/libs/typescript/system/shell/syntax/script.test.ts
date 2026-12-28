import { inspect } from 'node:util';
import { assert, it, layer } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Script } from '@rasm/shell/syntax/script';
import { Array, Effect, Formatter, Option, Redactable, Redacted, Schema, Struct } from 'effect';
import { processor } from 'sh-syntax/sync';
import { InstalledDialects } from '#/installed-dialects';

// --- [TESTS] ---------------------------------------------------------------------------

it('keeps quoted tildes literal and declines home expansion even with a known home', () => {
    const parse = Script.parseCommand(processor, Dialect.of('bash', { environment: { HOME: '/home/artist' } }));
    assert.deepStrictEqual(parse('cc "~/file"'), Option.some(['cc', '~/file']));
    assert.deepStrictEqual(parse('cc ~/file'), Option.none());
    assert.deepStrictEqual(parse('cc path=~/file'), Option.none());
});

it('keeps empty arguments, escaped paths and quoted operators in one literal command', () => {
    const parse = Script.parseCommand(processor, Dialect.of('bash'));
    assert.deepStrictEqual(parse(String.raw`cc -I "" -DNAME=\"ink\" @build\ flags.rsp '&&' \&\& "\$file" \{a,b\}`), Option.some(['cc', '-I', '', '-DNAME="ink"', '@build flags.rsp', '&&', '&&', '$file', '{a,b}']));
});

it('selects a unique command only when every command in the foreground chain is literal', () => {
    const parse = Script.parseCommand(processor, Dialect.of('bash'));
    const source = 'cd out && cc "a && b" && touch done';
    const compiler = ([program]: readonly string[]) => program === 'cc';
    assert.deepStrictEqual(parse(source), Option.none());
    assert.deepStrictEqual(parse(source, compiler), Option.some(['cc', 'a && b']));
    assert.deepStrictEqual(parse(`${source} && cc other`, compiler), Option.none());
    assert.deepStrictEqual(parse(`${source} && touch "$name"`, compiler), Option.none());
    assert.deepStrictEqual(parse(`${source} >log`, compiler), Option.none());
});

layer(InstalledDialects.layer, { excludeTestServices: true })('script', (suite) => {
    // --- [EXECUTION]

    suite.effect(
        'executes redacted expressions with their secrets while every display, serialization, and argv view hides them',
        Effect.fnUntraced(function* () {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const secret = 'hunter2 "and" it\'s';
            const script = yield* shell.script(standard.bash)`rec ${Redacted.make(secret)} "${Redacted.make(secret, { label: 'token' })}" ${['open', Redacted.make(secret)]} plain`;
            const [{ records }, json] = yield* Effect.all([installedShell.run(script.argv()), Schema.encodeUnknownEffect(Schema.fromJsonString(Schema.Unknown))(script)]);
            const displays = [Formatter.format(script), script.pipe(Redactable.redact, Formatter.format), Formatter.format(script.argv()), json, inspect(script)];
            assertTrue(Redacted.isRedacted(script.argv()[2]));
            assert.deepStrictEqual(records.map(Struct.get('args')), [[secret, secret, 'open', secret, 'plain']]);
            assert.isEmpty(displays.filter((text) => text.includes('hunter2')));
            assert.strictEqual(script.toString(), 'rec <redacted> "<redacted:token>" open <redacted> plain');
        }),
    );

    suite.effect(
        'forwards the script name and each trailing operand to the real shell',
        Effect.fnUntraced(function* () {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const script = yield* shell.parse('rec "$0" "$@"', { dialect: standard.bash });
            const argv = script.argv('alpha', '', '𝄞 two words');
            const { exit, records } = yield* installedShell.run(argv);
            assert.strictEqual(typeof argv[2], 'string');
            assert.deepStrictEqual([exit, records.map(Struct.get('args'))], [0, [[standard.bash.binary, 'alpha', '', '𝄞 two words']]]);
        }),
    );

    // --- [ANALYSIS]

    suite.effect.each([{ source: 'rec 𝄞 >out', command: Option.some('rec 𝄞 >out') }, ...['>out', 'x=1 rec 𝄞', '! rec 𝄞', 'rec 𝄞 &', 'rec 𝄞 | rec next', 'rec 𝄞; rec next'].map((source) => ({ source, command: Option.none<string>() }))])(
        'identifies the simple command in $source',
        Effect.fnUntraced(function* ({ source, command }) {
            const { shell, standard } = yield* InstalledDialects;
            const script = yield* shell.parse(source, { dialect: standard.bash });
            assert.deepStrictEqual(
                Option.map(script.simpleCommand, (stmt) => source.slice(script.tree.start(stmt), script.tree.bodyEnd(stmt))),
                command,
            );
        }),
    );

    suite.effect(
        'returns known text only for exact unredacted words',
        Effect.fnUntraced(function* () {
            const { shell, standard } = yield* InstalledDialects;
            const script = yield* shell.script(standard.bash)`rec plain ${Redacted.make('secret')} *.txt "$$"`;
            const texts = script.tree.nodes('Word').map((word) => script.expand(word).text);
            assert.deepStrictEqual(texts, [Option.some('rec'), Option.some('plain'), Option.none(), Option.none(), Option.none()]);
        }),
    );

    suite.effect.each([
        { source: 'x="a b"; y() { x="$x c"; }; y; cd /; set -- p q; false', runs: true },
        { source: 'x=1; shift 5; (x=2; cd /; exit 4)', runs: true },
        { source: 'x=1; [ "$x" ] && exit 3', runs: false },
        { source: 'set -e; x=1; false; x=2', runs: false },
    ])(
        'states what $source leaves for the next command in bash',
        Effect.fnUntraced(function* ({ source, runs }) {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const script = yield* shell.parse(source, { dialect: standard.bash, cwd: installedShell.workspace });
            const [after, { records }] = yield* Effect.all([script.after, installedShell.run([standard.bash.binary, '-c', `${source}\nrec "$?" "$x" "$PWD" "$#"`], {}, installedShell.workspace)]);
            const left = Option.map(after, (scope) => ['?', 'x', 'PWD', '#'].map((name) => scope.get(name).text));
            assert.deepStrictEqual([Array.fromOption(left), records.length], [records.map(({ args }) => args.map(Option.some)), runs ? 1 : 0]);
        }),
    );
});
