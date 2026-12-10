import { inspect } from 'node:util';
import { assert, it } from '@effect/vitest';
import { Shell } from '@rasm/shell/shell';
import { Arbitrary, Array, Effect, Formatter, Option, Redactable, Redacted, Result, Schema, Struct } from 'effect';
import { Dialects } from '#/dialects';
import { Oracle } from '#/oracle';

// --- [TYPES] ---------------------------------------------------------------------------

type Template = ReturnType<Shell['Service']['script']>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const special = ["'", '"', '$', '`', '\\', '\n', '\nEOF\n', 'EOF', ' ', '\t', '\n\t', '*', '?', '[', ']', '~', '!', '{', '}', ',', '..', '#', ';', '&', '|', '<', '>', '(', ')', '=', '-', '+', '%', '^', 'a', 'é', '𝄞', `\${x}`, '\\\n', 'y=1'] as const;
const unit = Arbitrary.schema(Schema.Union([Schema.Literals(special), Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(1))]).check(Schema.makeFilter((text) => !text.includes('\0') && text.isWellFormed())));
const value = Arbitrary.map(Arbitrary.array(unit, { maxLength: 12 }), (units) => units.join(''));
const lined = Arbitrary.filter(value, (text) => !`<${text}>`.split('\n').some((line) => line === 'EOF' || line.startsWith('\t')));
const posixy = Arbitrary.map(Arbitrary.array(Arbitrary.schema(Schema.Literals([',', '..', '.', 'a', '1', '-', '+', '/', '@', ':', '_'])), { maxLength: 6 }), (units) => units.join(''));
const heredocs = [
    { opening: "<<'EOF'", closing: 'EOF', build: (script: Template, held: string) => script`rec <<'EOF'\n<${held}>\nEOF\n` },
    { opening: '<<EOF', closing: 'EOF', build: (script: Template, held: string) => script`rec <<EOF\n<${held}>\nEOF\n` },
    { opening: "<<-'EOF'", closing: '\tEOF', build: (script: Template, held: string) => script`rec <<-'EOF'\n\t<${held}>\n\tEOF\n` },
    { opening: '<<-EOF', closing: '\tEOF', build: (script: Template, held: string) => script`rec <<-EOF\n\t<${held}>\n\tEOF\n` },
    { opening: "<<$'EOF'", closing: 'EOF', build: (script: Template, held: string) => script`rec <<$'EOF'\n<${held}>\nEOF\n` },
] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(Dialects.layer, { excludeTestServices: true })('construction', (suite) => {
    Struct.keys(Oracle.charsets).forEach((charset) => {
        suite.effect.prop(
            `carries any value through every portable hole site and heredoc form, and any operands through argv, as exactly their text, or refuses one inside a quoted command substitution where the shell brace-expands quotes nested there, under the ${charset} charset`,
            [Arbitrary.schema(Schema.Literals(['sh', '/bin/sh', 'bash', 'zsh'])), value, value, Arbitrary.schema(Schema.Boolean), Arbitrary.array(value, { maxLength: 4 }), Arbitrary.schema(Schema.Literals([0, 1, 2, 3])), lined, Arbitrary.array(value, { maxLength: 3 })],
            Effect.fnUntraced(function* ([shell, held, other, same, list, form, body, operands]) {
                const [{ script }, oracle, { localized }] = yield* Effect.all([Shell, Oracle, Dialects]);
                const named = localized[charset];
                const right = same ? held : other;
                const [attempt, heredoc, binary] = yield* Effect.all([
                    Effect.result(script(named[shell])`case ${held} in ${right}) v=same;; *) v=apart;; esac; rec "$v" ${held} "<${held}>" '<${held}>' "$(printf %s ${held})" "$(printf %s "<${held}>")" "$(printf %s '<${held}>')" first ${list} last "$0" "$@"`),
                    heredocs[form].build(script(named[shell]), body),
                    oracle.located(shell),
                ]);
                const written = oracle.run(heredoc.argv(), Oracle.charsets[charset]);
                const executions = attempt.pipe(Result.match({ onFailure: () => [written], onSuccess: (built) => [oracle.run(built.argv(...operands, Redacted.make('kept')), Oracle.charsets[charset]), written] }));
                const ran = yield* Effect.all(executions, { concurrency: 'unbounded' });
                assert.deepStrictEqual(
                    [Result.match(attempt, { onFailure: ({ reason }) => [reason, named[shell].supports('commandQuotes')], onSuccess: () => [] }), ran.flatMap(Struct.get('records')).map(Struct.pick(['args', 'input']))],
                    [
                        Result.isFailure(attempt) ? [{ _tag: 'Construction', hole: 6, kind: 'Braces' }, false] : [],
                        [...(Result.isSuccess(attempt) ? [{ args: [held === right ? 'same' : 'apart', held, `<${held}>`, `<${held}>`, held.replace(/\n+$/u, ''), `<${held}>`, `<${held}>`, 'first', ...list, 'last', binary, ...operands, 'kept'], input: '' }] : []), { args: [], input: `<${body}>\n` }],
                    ],
                );
            }),
            { arbitrary: { runs: 60, seed: 2026 } },
        );

        suite.effect.prop(
            `carries any value through brace alternatives, a here-string, a [[ ]] operand, and an ANSI-C quoted heredoc as exactly its text, under the ${charset} charset`,
            [Arbitrary.schema(Schema.Literals(['bash', 'zsh'])), value, value, Arbitrary.schema(Schema.Boolean), posixy, lined],
            Effect.fnUntraced(function* ([shell, held, other, same, bare, body]) {
                const [{ script }, oracle, { localized }] = yield* Effect.all([Shell, Oracle, Dialects]);
                const named = localized[charset];
                const right = same ? held : other;
                const [built, heredoc] = yield* Effect.all([script(named[shell])`[[ ${held} == ${right} ]] && v=same || v=apart; rec "$v" {x,${held}} {x,${bare}} <<< ${held}`, heredocs[4].build(script(named[shell]), body)]);
                const ran = yield* Effect.all([oracle.run(built.argv(), Oracle.charsets[charset]), oracle.run(heredoc.argv(), Oracle.charsets[charset])], { concurrency: 'unbounded' });
                assert.deepStrictEqual(ran.flatMap(Struct.get('records')).map(Struct.pick(['args', 'input'])), [
                    { args: [held === right ? 'same' : 'apart', 'x', held, 'x', bare], input: `${held}\n` },
                    { args: [], input: `<${body}>\n` },
                ]);
            }),
            { arbitrary: { runs: 60, seed: 2026 } },
        );
    });

    suite.effect.each(Array.cartesianWith(['bash', 'zsh'] as const, heredocs, (dialect, form) => ({ dialect, ...form })))(
        '$dialect $opening refuses a value containing a standalone delimiter, which the shell cannot preserve',
        Effect.fnUntraced(function* ({ dialect, opening, closing, build }) {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const body = 'alpha\nEOF\n# beta';
            const [error, reference] = yield* Effect.all([Effect.flip(build(shell.script(named[dialect]), body)), oracle.shell(dialect, `rec ${opening}\n<${body}>\n# ${closing}\n`)]);
            assert.deepStrictEqual(error.reason, { _tag: 'Construction', hole: 0, kind: 'Delimiter' });
            assert.strictEqual(reference.exit, 0);
            assert.deepStrictEqual(reference.records.map(Struct.get('input')), ['<alpha\n']);
        }),
    );

    suite.effect.each(Array.cartesianWith(['bash', 'zsh'] as const, heredocs.slice(2, 4), (dialect, form) => ({ dialect, ...form })))(
        '$dialect $opening refuses a value containing an interior leading tab that the shell strips',
        Effect.fnUntraced(function* ({ dialect, opening, closing, build }) {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const body = 'alpha\n\tbeta';
            const [error, reference] = yield* Effect.all([Effect.flip(build(shell.script(named[dialect]), body)), oracle.shell(dialect, `rec ${opening}\n\t<${body}>\n${closing}\n`)]);
            assert.deepStrictEqual(error.reason, { _tag: 'Construction', hole: 0, kind: 'Delimiter' });
            assert.strictEqual(reference.exit, 0);
            assert.deepStrictEqual(reference.records.map(Struct.get('input')), ['<alpha\nbeta>\n']);
        }),
    );

    suite.effect.each(Array.cartesianWith(['bash', 'zsh'] as const, heredocs, (dialect, form) => ({ dialect, ...form })))(
        '$dialect $opening preserves a non-delimiting occurrence and a mid-line tab',
        Effect.fnUntraced(function* ({ dialect, opening, closing, build }) {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const body = 'alpha EOF\nbeta\tgamma';
            const built = yield* build(shell.script(named[dialect]), body);
            const [actual, reference] = yield* Effect.all([oracle.run(built.argv()), oracle.shell(dialect, `rec ${opening}\n<${body}>\n${closing}\n`)]);
            assert.strictEqual(reference.exit, 0);
            assert.deepStrictEqual(reference.records.map(Struct.get('input')), [`<${body}>\n`]);
            assert.strictEqual(actual.exit, 0);
            assert.deepStrictEqual(actual.records.map(Struct.get('input')), reference.records.map(Struct.get('input')));
        }),
    );

    suite.effect.each([
        { name: 'program word', build: (script: Template) => script`${'rec'} a`, args: [['a']] },
        { name: 'program after command', build: (script: Template) => script`command ${'rec'} b`, args: [['b']] },
        { name: 'program list after assignment', build: (script: Template) => script`X=1 ${['rec', 'c']}`, args: [['c']] },
        { name: 'numeric and boolean values', build: (script: Template) => script`rec ${-1.5} ${true} ${[0, false]}`, args: [['-1.5', 'true', '0', 'false']] },
        { name: 'whole brace words', build: (script: Template) => script`rec {${'1..3'}} {${'a,b'}}`, args: [['{1..3}', '{a,b}']] },
        { name: 'literal regex metacharacter', build: (script: Template) => script`[[ xb.y =~ ${'b.'} ]] && rec has; [[ abc =~ ${'b.'} ]] || rec lacks`, args: [['has'], ['lacks']] },
    ])(
        'preserves $name in bash',
        Effect.fnUntraced(function* ({ build, args }) {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const built = yield* build(shell.script(named.bash));
            const ran = yield* oracle.run(built.argv());
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), args);
        }),
    );

    suite.effect(
        'carries an argument after words naming a shell without treating it as source',
        Effect.fnUntraced(function* () {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const built = yield* shell.script(named.bash)`rec sh "$0" ${'plain text'}`;
            const ran = yield* oracle.run(built.argv());
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [['sh', named.bash.binary, 'plain text']]);
        }),
    );

    suite.effect.each([
        { name: 'global alias', build: (script: Template) => script`rec ${'G'} ${['G']}`, raw: 'rec G G', actual: ['G', 'G'], reference: ['mid', 'mid'] },
        { name: 'ignored braces', build: (script: Template) => script`rec {${'1..3'}}`, raw: 'rec {1..3}', actual: ['{1..3}'], reference: ['{1..3}'] },
    ])(
        'preserves $name under zsh startup options',
        Effect.fnUntraced(function* ({ build, raw, actual, reference }) {
            const [shell, oracle, { probed }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const home = yield* oracle.zshenv('alias -g G=mid; setopt ignorebraces');
            const environment = { ZDOTDIR: home };
            const dialect = yield* probed('zsh', environment);
            const built = yield* build(shell.script(dialect));
            const [carried, unquoted] = yield* Effect.all([oracle.run(built.argv(), environment), oracle.shell('zsh', raw, environment)]);
            assert.strictEqual(carried.exit, 0);
            assert.strictEqual(unquoted.exit, 0);
            assert.deepStrictEqual(carried.records.map(Struct.get('args')), [actual]);
            assert.deepStrictEqual(unquoted.records.map(Struct.get('args')), [reference]);
        }),
    );

    suite.effect(
        'runs redacted holes with their values while its text, argv, JSON, and every formatted form hide each and show the rest',
        Effect.fnUntraced(function* () {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const secret = 'hunter2 "and" it\'s';
            const built = yield* shell.script(named.bash)`rec ${Redacted.make(secret)} "${Redacted.make(secret, { label: 'token' })}" ${['open', Redacted.make(secret)]} plain`;
            const [{ records }, json] = yield* Effect.all([oracle.run(built.argv()), Schema.encodeUnknownEffect(Schema.fromJsonString(Schema.Unknown))(built)]);
            const shown = [Formatter.format(built), built.pipe(Redactable.redact, Formatter.format), Formatter.format(built.argv()), json, inspect(built)];
            assert.deepStrictEqual([records.map(({ args }) => args), shown.filter((text) => text.includes('hunter2')), built.toString()], [[[secret, secret, 'open', secret, 'plain']], [], 'rec <redacted> "<redacted:token>" open <redacted> plain']);
        }),
    );

    suite.effect.each([
        { name: 'arithmetic comparison', dialect: 'bash', build: (script: Template) => script`[[ ${'3'} -eq 1 ]]`, kind: 'Position' },
        { name: 'variable test', dialect: 'bash', build: (script: Template) => script`[[ -v ${'name'} ]]`, kind: 'Position' },
        { name: 'test variable name', dialect: 'bash', build: (script: Template) => script`test -v ${'name'}`, kind: 'Position' },
        { name: 'printf variable option', dialect: 'bash', build: (script: Template) => script`printf -v ${'name'} x`, kind: 'Position' },
        { name: 'attached printf variable option', dialect: 'bash', build: (script: Template) => script`printf -v${'name'} x`, kind: 'Position' },
        { name: 'read variable', dialect: 'bash', build: (script: Template) => script`read ${'name'} <<< x`, kind: 'Position' },
        { name: 'array declaration', dialect: 'bash', build: (script: Template) => script`declare -a x=${'(1 2)'}`, kind: 'Position' },
        { name: 'reference declaration', dialect: 'bash', build: (script: Template) => script`declare -n r=${'name'}`, kind: 'Position' },
        { name: 'script evaluation', dialect: 'bash', build: (script: Template) => script`eval ${':'}`, kind: 'Position' },
        { name: 'command-qualified evaluation', dialect: 'bash', build: (script: Template) => script`command eval ${':'}`, kind: 'Position' },
        { name: 'script evaluation in a substitution', dialect: 'bash', build: (script: Template) => script`eval "$(printf %s ${':'})"`, kind: 'Position' },
        { name: 'shell source operand', dialect: 'bash', build: (script: Template) => script`/bin/sh -c ${':'}`, kind: 'Position' },
        { name: 'remote script operand', dialect: 'bash', build: (script: Template) => script`ssh host ${':'}`, kind: 'Position' },
        { name: 'coprocess name', dialect: 'bash', build: (script: Template) => script`coproc ${'a b'} { :; }; wait`, kind: 'Position' },
        { name: 'delimiter in nested substitution', dialect: 'bash', build: (script: Template) => script`rec <<EOF\n$(printf %s ${'a\nEOF\nb'})\nEOF\n`, kind: 'Delimiter' },
        { name: 'leading tab in nested substitution', dialect: 'bash', build: (script: Template) => script`rec <<-EOF\n\t$(printf %s ${'a\n\tb'})\n\tEOF\n`, kind: 'Delimiter' },
        { name: 'repeat count', dialect: 'zsh', build: (script: Template) => script`repeat ${'3'} do :; done`, kind: 'Position' },
        { name: 'brace range', dialect: 'zsh', build: (script: Template) => script`rec {${'1..3'}}`, kind: 'Position' },
        { name: 'regex operand', dialect: 'zsh', build: (script: Template) => script`[[ abc =~ ${'a.c'} ]]`, kind: 'Position' },
        { name: 'print variable', dialect: 'zsh', build: (script: Template) => script`print -v ${'name'} x`, kind: 'Position' },
        { name: 'integer typeset', dialect: 'zsh', build: (script: Template) => script`typeset -i n=${'3'}`, kind: 'Position' },
        { name: 'integer declaration', dialect: 'zsh', build: (script: Template) => script`integer n=${'3'}`, kind: 'Position' },
    ] as const)(
        '$dialect refuses interpolation at $name as $kind',
        Effect.fnUntraced(function* ({ dialect, build, kind }) {
            const [shell, { named }] = yield* Effect.all([Shell, Dialects]);
            const error = yield* Effect.flip(build(shell.script(named[dialect])));
            assert.deepStrictEqual(error.reason, { _tag: 'Construction', hole: 0, kind });
        }),
    );

    suite.effect.each(['/bin/sh', 'bash', 'dash'] as const)(
        'refuses a value %s brace-expands inside quotes nested in a command substitution where its brace expansion reads them, and carries one the substitution holds outside nested quotes, as those words written with the value show',
        Effect.fnUntraced(function* (shell) {
            const [{ script }, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const dialect = named[shell];
            const [refused, outside, { records }] = yield* Effect.all([
                Effect.match(script(dialect)`rec "$(printf %s "<${'{,}'}>")"`, { onSuccess: () => Option.none(), onFailure: ({ reason }) => Option.some(reason) }),
                script(dialect)`rec "$(printf %s ${'{,}'})"`,
                oracle.run([dialect.binary, '-c', 'rec "$(printf %s "<{,}>")"']),
            ]);
            const carried = yield* oracle.run(outside.argv());
            assert.deepStrictEqual([refused, records.map(({ args }) => args), carried.records.map(({ args }) => args)], [...(dialect.supports('commandQuotes') ? [Option.none(), [['<{,}>']]] : [Option.some({ _tag: 'Construction', hole: 0, kind: 'Braces' }), [['<>', '<>']]]), [['{,}']]]);
        }),
    );

    suite.effect.each([
        { name: 'arithmetic', dialect: 'bash', build: (script: Template) => script`rec $(( ${'v'} + 1 ))`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'comment', dialect: 'bash', build: (script: Template) => script`rec x # ${'v'}`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'parameter expansion', dialect: 'bash', build: (script: Template) => script`rec \${x:-${'v'}}`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'backquotes', dialect: 'bash', build: (script: Template) => script`rec \`rec ${'v'}\``, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'after dollar sign', dialect: 'bash', build: (script: Template) => script`rec $${'v'}`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'after backslash', dialect: 'bash', build: (script: Template) => script`rec "\\${'v'}"`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'heredoc delimiter', dialect: 'bash', build: (script: Template) => script`rec <<${'v'}\nbody\nEOF\n`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'ANSI-C quoted string', dialect: 'bash', build: (script: Template) => script`rec $'${'v'}'`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'array inside double quotes', dialect: 'bash', build: (script: Template) => script`rec "x${['a', 'b']}"`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'array beside quoted text in one word', dialect: 'bash', build: (script: Template) => script`rec "x"${['a', 'b']}`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'array as assignment value', dialect: 'bash', build: (script: Template) => script`X=${['a', 'b']} rec`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'value holding NUL', dialect: 'bash', build: (script: Template) => script`rec ${'a\0b'}`, reason: { _tag: 'Construction', hole: 0, kind: 'Value' } },
        { name: 'invalid escape before hole', dialect: 'bash', build: (script: Template) => script`rec \u00ZZ ${'v'}`, reason: { _tag: 'Construction', hole: 0, kind: 'Escape' } },
        { name: 'invalid escape after hole', dialect: 'zsh', build: (script: Template) => script`rec ${'v'} \u`, reason: { _tag: 'Construction', hole: 1, kind: 'Escape' } },
        { name: 'bash syntax under dash', dialect: 'dash', build: (script: Template) => script`[[ -n ${'v'} ]]`, reason: { _tag: 'Dialect' } },
        { name: 'syntax error after hole at offset in text without holes', dialect: 'bash', build: (script: Template) => script`rec ${'value'} "open`, reason: { _tag: 'Syntax', offset: Option.some('rec  "open'.indexOf('"')), incomplete: true } },
    ] as const)(
        '$dialect refuses $name at the reported source location',
        Effect.fnUntraced(function* ({ dialect, build, reason }) {
            const [shell, { named }] = yield* Effect.all([Shell, Dialects]);
            const error = yield* Effect.flip(build(shell.script(named[dialect])));
            assert.deepStrictEqual(error.reason, reason);
        }),
    );

    suite.effect.each(['bash', 'zsh'] as const)(
        '%s splices an argument Word from its origin as syntax, preserving quoting and expansion',
        Effect.fnUntraced(function* (dialect) {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const origin = yield* shell.read('rec "$X"', { dialect: named[dialect] });
            const word = Option.getOrThrow(Array.last(origin.tree.nodes('Word')));
            const built = yield* shell.script(origin)`rec before ${word} after`;
            const ran = yield* oracle.run(built.argv(), { X: 'two words' });
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [['before', 'two words', 'after']]);
        }),
    );

    suite.effect(
        'splices a parameter WordPart from its origin as syntax',
        Effect.fnUntraced(function* () {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const origin = yield* shell.read('rec prefix$X', { dialect: named.bash });
            const part = Option.getOrThrow(Array.head(origin.tree.nodes('ParamExp')));
            const built = yield* shell.script(origin)`rec ${part}`;
            const ran = yield* oracle.run(built.argv(), { X: 'pear' });
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [['pear']]);
        }),
    );

    suite.effect(
        'splices a redacted argument from its origin without exposing its text',
        Effect.fnUntraced(function* () {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const origin = yield* shell.script(named.bash)`rec ${Redacted.make('two words', { label: 'example' })}`;
            const word = Option.getOrThrow(Array.last(origin.tree.nodes('Word')));
            const built = yield* shell.script(origin)`rec ${word} visible`;
            const ran = yield* oracle.run(built.argv());
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [['two words', 'visible']]);
            assert.strictEqual(built.toString(), 'rec <redacted:example> visible');
        }),
    );

    suite.effect(
        'refuses an AST word without its originating Script',
        Effect.fnUntraced(function* () {
            const [shell, { named }] = yield* Effect.all([Shell, Dialects]);
            const origin = yield* shell.read('rec old', { dialect: named.bash });
            const word = Option.getOrThrow(Array.last(origin.tree.nodes('Word')));
            const error = yield* Effect.flip(shell.script(named.bash)`rec ${word}`);
            assert.deepStrictEqual(error.reason, { _tag: 'Construction', hole: 0, kind: 'Value' });
        }),
    );
});
