import { assert, layer } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Arbitrary, Array, Effect, Option, Path, Redacted, Result, Schema, Stream, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import shSyntax from 'sh-syntax/package.json' with { type: 'json' };
import { InstalledDialects } from '#/installed-dialects';
import { InstalledShell } from '#/installed-shell';

// --- [TYPES] ---------------------------------------------------------------------------

const BrowserLoad = Schema.fromJsonString(Schema.Struct({ reached: Schema.Array(Schema.String), left: Schema.Array(Schema.String), syntax: Schema.Unknown }));

// --- [FIXTURES] ------------------------------------------------------------------------

const unit = Arbitrary.schema(
    Schema.Union([
        Schema.Literals(["'", '"', '$', '`', '\\', '\n', '\nEOF\n', 'EOF', ' ', '\t', '\n\t', '*', '?', '[', ']', '~', '!', '{', '}', ',', '..', '#', ';', '&', '|', '<', '>', '(', ')', '=', '-', '+', '%', '^', 'a', 'é', '𝄞', `\${x}`, '\\\n', 'y=1']),
        Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(1)),
    ]).check(Schema.makeFilter((text) => !text.includes('\0') && text.isWellFormed())),
);
const value = Arbitrary.map(Arbitrary.array(unit, { maxLength: 12 }), (units) => units.join(''));
const heredocBody = Arbitrary.filter(value, (text) => !`<${text}>`.split('\n').some((line) => line === 'EOF' || line.startsWith('\t')));
const bareBraceValue = Arbitrary.map(Arbitrary.array(Arbitrary.schema(Schema.Literals([',', '..', '.', 'a', '1', '-', '+', '/', '@', ':', '_'])), { maxLength: 6 }), (units) => units.join(''));
const template = (...call: Parameters<ReturnType<Shell['Service']['script']>>) => call;
const heredocs = [
    { opening: "<<'EOF'", closing: 'EOF', prefix: '', source: (text: string) => template`rec <<'EOF'\n<${text}>\nEOF\n` },
    { opening: '<<EOF', closing: 'EOF', prefix: '', source: (text: string) => template`rec <<EOF\n<${text}>\nEOF\n` },
    { opening: "<<-'EOF'", closing: '\tEOF', prefix: '\t', source: (text: string) => template`rec <<-'EOF'\n\t<${text}>\n\tEOF\n` },
    { opening: '<<-EOF', closing: '\tEOF', prefix: '\t', source: (text: string) => template`rec <<-EOF\n\t<${text}>\n\tEOF\n` },
    { opening: "<<$'EOF'", closing: 'EOF', prefix: '', source: (text: string) => template`rec <<$'EOF'\n<${text}>\nEOF\n` },
] as const;

// --- [TESTS] ---------------------------------------------------------------------------

layer(InstalledDialects.layer, { excludeTestServices: true })('shell', (it) => {
    it.effect.prop(
        'carries any value through portable expression sites, heredocs, and argv as its exact text, refusing nested command-substitution braces only when the dialect expands them',
        {
            charset: Schema.Literals(Struct.keys(InstalledShell.charsets)),
            shell: Schema.Literals(['sh', '/bin/sh', 'bash', 'zsh']),
            content: value,
            other: value,
            same: Schema.Boolean,
            list: Arbitrary.array(value, { maxLength: 4 }),
            form: Schema.Literals([0, 1, 2, 3]),
            body: heredocBody,
            operands: Arbitrary.array(value, { maxLength: 3 }),
        },
        Effect.fnUntraced(function* ({ charset, shell, content, other, same, list, form, body, operands }) {
            const [{ script }, installedShell, installed] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const dialect = installed[charset][shell];
            const right = same ? content : other;
            const [attempt, heredoc, binary] = yield* Effect.all([
                Effect.result(script(dialect)`case ${content} in ${right}) v=same;; *) v=apart;; esac; rec "$v" ${content} "<${content}>" '<${content}>' "$(printf %s ${content})" "$(printf %s "<${content}>")" "$(printf %s '<${content}>')" first ${list} last "$0" "$@"`),
                script(dialect)(...heredocs[form].source(body)),
                installedShell.locate(shell),
            ]);
            const scripts = attempt.pipe(Result.getSuccess, Option.toArray);
            const runs = yield* Effect.forEach([...scripts.map((each) => each.argv(...operands, Redacted.make('kept'))), heredoc.argv()], (argv) => installedShell.run(argv, InstalledShell.charsets[charset]), { concurrency: 'unbounded' });
            assert.deepStrictEqual(
                runs.map(({ exit, records }) => ({ exit, records: records.map(Struct.pick(['args', 'input'])) })),
                [
                    ...scripts.map(() => ({ exit: 0, records: [{ args: [content === right ? 'same' : 'apart', content, `<${content}>`, `<${content}>`, content.replace(/(?<!\n)\n+$/v, ''), `<${content}>`, `<${content}>`, 'first', ...list, 'last', binary, ...operands, 'kept'], input: '' }] })),
                    { exit: 0, records: [{ args: [], input: `<${body}>\n` }] },
                ],
            );
            assert.deepStrictEqual(
                Result.mapError(attempt, ({ reason }) => [reason, dialect.supports('commandQuotes'), content.includes('{') && content.includes('}')]),
                Result.mapError(attempt, () => [{ _tag: 'Interpolation', expression: 6, kind: 'Braces' } as const, false, true]),
            );
        }),
        { arbitrary: { runs: 80, seed: 2026 } },
    );

    it.effect.prop(
        'carries any value through bash and zsh brace alternatives, here-strings, [[ ]] operands, and ANSI-C heredocs as its exact text',
        { charset: Schema.Literals(Struct.keys(InstalledShell.charsets)), shell: Schema.Literals(['bash', 'zsh']), content: value, other: value, same: Schema.Boolean, bare: bareBraceValue, body: heredocBody },
        Effect.fnUntraced(function* ({ charset, shell, content, other, same, bare, body }) {
            const [{ script }, installedShell, installed] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const dialect = installed[charset][shell];
            const right = same ? content : other;
            const [command, heredoc] = yield* Effect.all([script(dialect)`[[ ${content} == ${right} ]] && v=same || v=apart; rec "$v" {x,${content}} {x,${bare}} <<< ${content}`, script(dialect)(...heredocs[4].source(body))]);
            const runs = yield* Effect.all([installedShell.run(command.argv(), InstalledShell.charsets[charset]), installedShell.run(heredoc.argv(), InstalledShell.charsets[charset])], { concurrency: 'unbounded' });
            assert.deepStrictEqual(
                runs.map(({ exit, records }) => ({ exit, records: records.map(Struct.pick(['args', 'input'])) })),
                [
                    { exit: 0, records: [{ args: [content === right ? 'same' : 'apart', 'x', content, 'x', bare], input: `${content}\n` }] },
                    { exit: 0, records: [{ args: [], input: `<${body}>\n` }] },
                ],
            );
        }),
        { arbitrary: { runs: 80, seed: 2026 } },
    );

    it.effect.each([
        { dialect: 'bash', body: 'alpha\nEOF\n# beta', corrupted: '<alpha\n', closingComment: '# ', ...heredocs[0] },
        { dialect: 'zsh', body: 'alpha\nEOF\n# beta', corrupted: '<alpha\n', closingComment: '# ', ...heredocs[4] },
        { dialect: 'bash', body: 'alpha\n\tbeta', corrupted: '<alpha\nbeta>\n', closingComment: '', ...heredocs[2] },
        { dialect: 'bash', body: 'alpha\n\tbeta', corrupted: '<alpha\nbeta>\n', closingComment: '', ...heredocs[3] },
    ] as const)(
        '$dialect $opening refuses a heredoc value that the real shell truncates or strips',
        Effect.fnUntraced(function* ({ dialect, opening, closing, prefix, body, corrupted, closingComment, source }) {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const [error, reference] = yield* Effect.all([Effect.flip(shell.script(standard[dialect])(...source(body))), installedShell.runShell(dialect, `rec ${opening}\n${prefix}<${body}>\n${closingComment}${closing}\n`)]);
            assert.deepStrictEqual(error.reason, { _tag: 'Interpolation', expression: 0, kind: 'Delimiter' });
            assert.strictEqual(reference.exit, 0);
            assert.deepStrictEqual(reference.records.map(Struct.get('input')), [corrupted]);
        }),
    );

    it.effect.each([
        { name: 'program word', source: template`${'rec'} a`, args: [['a']] },
        { name: 'program after command wrapper', source: template`command ${'rec'} b`, args: [['b']] },
        { name: 'program list after assignment', source: template`X=1 ${['rec', 'c']}`, args: [['c']] },
        { name: 'numeric and boolean values', source: template`rec ${-1.5} ${true} ${[0, false]}`, args: [['-1.5', 'true', '0', 'false']] },
        { name: 'whole brace words', source: template`rec {${'1..3'}} {${'a,b'}}`, args: [['{1..3}', '{a,b}']] },
        { name: 'literal regex metacharacter', source: template`[[ xb.y =~ ${'b.'} ]] && rec has; [[ abc =~ ${'b.'} ]] || rec lacks`, args: [['has'], ['lacks']] },
        { name: 'argument after words naming a shell', source: template`rec sh "$0" ${'plain text'}`, args: [['sh', '$0', 'plain text']] },
        { name: 'literal placeholder text beside an expression', source: template`rec +expression0_ ${'value'}`, args: [['+expression0_', 'value']] },
        { name: 'even trailing backslashes before an expression', source: template`rec "\\\\${'v'}"`, args: [[String.raw`\v`]] },
    ])(
        'preserves $name in bash',
        Effect.fnUntraced(function* ({ source, args }) {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const script = yield* shell.script(standard.bash)(...source);
            const run = yield* installedShell.run(script.argv());
            assert.strictEqual(run.exit, 0);
            assert.deepStrictEqual(run.records.map(Struct.get('args')), args.map(Array.map((arg) => (arg === '$0' ? standard.bash.binary : arg))));
        }),
    );

    it.effect.each([
        { name: 'global alias', startup: 'alias -g G=mid', source: template`rec ${'G'} ${['G']}`, raw: 'rec G G', actual: ['G', 'G'], unquoted: ['mid', 'mid'] },
        { name: 'command-position alias', startup: `alias rec='rec expanded'`, source: template`${'rec'} a`, raw: 'rec a', actual: ['a'], unquoted: ['expanded', 'a'] },
        { name: 'ignored braces', startup: 'setopt ignorebraces', source: template`rec {${'1..3'}}`, raw: 'rec {1..3}', actual: ['{1..3}'], unquoted: ['{1..3}'] },
    ])(
        'preserves $name under zsh startup options',
        Effect.fnUntraced(function* ({ startup, source, raw, actual, unquoted }) {
            const [shell, installedShell, { start }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const { dialect, environment } = yield* start('zsh', { startup });
            const script = yield* shell.script(dialect)(...source);
            const [carried, direct] = yield* Effect.all([installedShell.run(script.argv(), environment), installedShell.runShell('zsh', raw, environment)]);
            assert.strictEqual(carried.exit, 0);
            assert.strictEqual(direct.exit, 0);
            assert.deepStrictEqual(carried.records.map(Struct.get('args')), [actual]);
            assert.deepStrictEqual(direct.records.map(Struct.get('args')), [unquoted]);
        }),
    );

    it.effect.each(['/bin/sh', 'bash', 'dash'] as const)(
        'refuses braces inside quotes nested in a command substitution exactly when %s brace-expands them',
        Effect.fnUntraced(function* (shell) {
            const [{ script }, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const dialect = standard[shell];
            const [refusal, outside, { records }] = yield* Effect.all([
                Effect.match(script(dialect)`rec "$(printf %s "<${'{,}'}>")"`, { onSuccess: () => Option.none(), onFailure: ({ reason }) => Option.some(reason) }),
                script(dialect)`rec "$(printf %s ${'{,}'})"`,
                installedShell.run([dialect.binary, '-c', 'rec "$(printf %s "<{,}>")"']),
            ]);
            const carried = yield* installedShell.run(outside.argv());
            assert.deepStrictEqual([refusal, records.map(({ args }) => args), carried.records.map(({ args }) => args)], [...(dialect.supports('commandQuotes') ? [Option.none(), [['<{,}>']]] : [Option.some({ _tag: 'Interpolation', expression: 0, kind: 'Braces' }), [['<>', '<>']]]), [['{,}']]]);
        }),
    );

    it.effect(
        'refuses those braces under a bash older than the installed one, which expands them',
        Effect.fnUntraced(function* () {
            const { script } = yield* Shell;
            const bash = Dialect.of('bash');
            const { reason } = yield* Effect.flip(script(new Dialect({ ...bash, features: bash.features.difference(new Set(['commandQuotes'])) }))`rec "$(printf %s "<${'{,}'}>")"`);
            assert.deepStrictEqual(reason, { _tag: 'Interpolation', expression: 0, kind: 'Braces' });
        }),
    );

    it.effect.each([
        { name: 'binary arithmetic test', dialect: 'bash', source: template`[[ ${'3'} -eq 1 ]]` },
        { name: 'unary variable test', dialect: 'bash', source: template`[[ -v ${'name'} ]]` },
        { name: 'test variable flag', dialect: 'bash', source: template`test -v ${'name'}` },
        { name: 'attached printf variable flag', dialect: 'bash', source: template`printf -v${'name'} x` },
        { name: 'read variable operand', dialect: 'bash', source: template`read ${'name'} <<< x` },
        { name: 'array declaration', dialect: 'bash', source: template`declare -a x=${'(1 2)'}` },
        { name: 'eval operand', dialect: 'bash', source: template`eval ${':'}` },
        { name: 'command-qualified eval', dialect: 'bash', source: template`command eval ${':'}` },
        { name: 'eval inside substitution', dialect: 'bash', source: template`eval "$(printf %s ${':'})"` },
        { name: 'shell -c source operand', dialect: 'bash', source: template`/bin/sh -c ${':'}` },
        { name: 'coprocess name', dialect: 'bash', source: template`coproc ${'a b'} { :; }; wait` },
        { name: 'repeat count', dialect: 'zsh', source: template`repeat ${'3'} do :; done` },
        { name: 'brace range in zsh', dialect: 'zsh', source: template`rec {${'1..3'}}` },
        { name: 'regex operand in zsh', dialect: 'zsh', source: template`[[ abc =~ ${'a.c'} ]]` },
        { name: 'arithmetic expansion', dialect: 'bash', source: template`rec $(( ${'v'} + 1 ))` },
        { name: 'comment', dialect: 'bash', source: template`rec x # ${'v'}` },
        { name: 'parameter expansion', dialect: 'bash', source: template`rec \${x:-${'v'}}` },
        { name: 'backquotes', dialect: 'bash', source: template`rec \`rec ${'v'}\`` },
        { name: 'after dollar sign', dialect: 'bash', source: template`rec $${'v'}` },
        { name: 'after odd trailing backslash', dialect: 'bash', source: template`rec "\\${'v'}"` },
        { name: 'heredoc delimiter', dialect: 'bash', source: template`rec <<${'v'}\nbody\nEOF\n` },
        { name: 'ANSI-C string', dialect: 'bash', source: template`rec $'${'v'}'` },
        { name: 'array inside double quotes', dialect: 'bash', source: template`rec "x${['a', 'b']}"` },
        { name: 'array beside quoted text', dialect: 'bash', source: template`rec "x"${['a', 'b']}` },
        { name: 'array as assignment value', dialect: 'bash', source: template`X=${['a', 'b']} rec` },
        { name: 'nameref declaration', dialect: 'bash', source: template`declare -n r=${'name'}` },
        { name: 'remote command operand', dialect: 'bash', source: template`ssh host ${':'}` },
        { name: 'print variable flag', dialect: 'zsh', source: template`print -v ${'name'} x` },
        { name: 'integer typeset', dialect: 'zsh', source: template`typeset -i n=${'3'}` },
        { name: 'integer declaration', dialect: 'zsh', source: template`integer n=${'3'}` },
    ] as const)(
        '$dialect refuses an expression at $name, which the shell reads as more than text',
        Effect.fnUntraced(function* ({ dialect, source }) {
            const [shell, { standard }] = yield* Effect.all([Shell, InstalledDialects]);
            const { reason } = yield* Effect.flip(shell.script(standard[dialect])(...source));
            assert.deepStrictEqual(reason, { _tag: 'Interpolation', expression: 0, kind: 'Position' });
        }),
    );

    it.effect.each([
        { name: 'delimiter in nested substitution', dialect: 'bash', source: template`rec <<EOF\n$(printf %s ${'a\nEOF\nb'})\nEOF\n`, reason: { _tag: 'Interpolation', expression: 0, kind: 'Delimiter' } },
        { name: 'leading tab in nested substitution', dialect: 'bash', source: template`rec <<-EOF\n\t$(printf %s ${'a\n\tb'})\n\tEOF\n`, reason: { _tag: 'Interpolation', expression: 0, kind: 'Delimiter' } },
        { name: 'NUL byte value', dialect: 'bash', source: template`rec ${'a\0b'}`, reason: { _tag: 'Interpolation', expression: 0, kind: 'Value' } },
        { name: 'invalid escape before expression', dialect: 'bash', source: template`rec \u00ZZ ${'v'}`, reason: { _tag: 'Interpolation', expression: 0, kind: 'Escape' } },
        { name: 'invalid escape after expression', dialect: 'zsh', source: template`rec ${'v'} \u`, reason: { _tag: 'Interpolation', expression: 1, kind: 'Escape' } },
        { name: 'bash syntax under dash', dialect: 'dash', source: template`[[ -n ${'v'} ]]`, reason: { _tag: 'Dialect' } },
        { name: 'syntax error offset after stripped placeholder', dialect: 'bash', source: template`rec ${'value'} "open`, reason: { _tag: 'Syntax', offset: Option.some(5), incomplete: true } },
    ] as const)(
        '$dialect refuses $name as $reason._tag',
        Effect.fnUntraced(function* ({ dialect, source, reason }) {
            const [shell, { standard }] = yield* Effect.all([Shell, InstalledDialects]);
            const error = yield* Effect.flip(shell.script(standard[dialect])(...source));
            assert.deepStrictEqual(error.reason, reason);
        }),
    );

    it.effect.each<{ readonly name: string; readonly source: Parameters<typeof template>; readonly type: 'Word' | 'ParamExp'; readonly splice: (node: Parameters<typeof template>[1]) => Parameters<typeof template>; readonly args: readonly string[]; readonly display: string }>([
        { name: 'an argument with its quoting and expansion', source: template`rec "$X"`, type: 'Word', splice: (node) => template`rec before ${node} after`, args: ['before', 'two words', 'after'], display: 'rec before "$X" after' },
        { name: 'a parameter beside text', source: template`rec prefix$X`, type: 'ParamExp', splice: (node) => template`rec "${'a'}" ${node}`, args: ['a', 'two', 'words'], display: 'rec "a" $X' },
        { name: 'a redacted argument with its label', source: template`rec ${Redacted.make('two words', { label: 'example' })}`, type: 'Word', splice: (node) => template`rec ${node} visible`, args: ['two words', 'visible'], display: 'rec <redacted:example> visible' },
    ])(
        'splices $name from its own script',
        Effect.fnUntraced(function* ({ source, type, splice, args, display }) {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const origin = yield* shell.script(standard.bash)(...source);
            const script = yield* shell.script(origin)(...splice(Option.getOrThrow(Array.last(origin.tree.nodes(type)))));
            const run = yield* installedShell.run(script.argv(), { X: 'two words' });
            assert.deepStrictEqual([run.exit, run.records.map(Struct.get('args')), script.toString()], [0, [args], display]);
        }),
    );

    it.effect.each<{ readonly name: string; readonly source: string; readonly into: 'origin' | 'other' | 'dialect'; readonly splice: (node: Parameters<typeof template>[1]) => Parameters<typeof template>; readonly kind: 'Value' | 'Position' }>([
        { name: 'a word into a dialect alone', source: 'rec old', into: 'dialect', splice: (node) => template`rec ${node}`, kind: 'Value' },
        { name: 'a word into another script', source: 'rec old', into: 'other', splice: (node) => template`rec ${node}`, kind: 'Value' },
        { name: 'a redirect target', source: 'rec > out', into: 'origin', splice: (node) => template`rec ${node}`, kind: 'Value' },
        { name: 'a word as the command', source: 'rec old', into: 'origin', splice: (node) => template`${node} a`, kind: 'Position' },
        { name: 'a word inside double quotes', source: 'rec old', into: 'origin', splice: (node) => template`rec "${node}"`, kind: 'Position' },
    ])(
        'refuses to splice $name as $kind',
        Effect.fnUntraced(function* ({ source, into, splice, kind }) {
            const [shell, { standard }] = yield* Effect.all([Shell, InstalledDialects]);
            const [origin, other] = yield* Effect.all([shell.parse(source, { dialect: standard.bash }), shell.parse('rec two', { dialect: standard.bash })]);
            const { reason } = yield* Effect.flip(shell.script({ origin, other, dialect: standard.bash }[into])(...splice(Option.getOrThrow(Array.last(origin.tree.nodes('Word'))))));
            assert.deepStrictEqual(reason, { _tag: 'Interpolation', expression: 0, kind });
        }),
    );

    it.effect.each([
        { binary: 'dash', source: '[[ -n x ]]' },
        { binary: '/bin/sh', source: '[[ -n x ]]' },
        { binary: 'bash', source: `: \${(f)x}` },
        { binary: 'zsh', source: `: \${(f)x}` },
    ] as const)(
        '$binary reads $source exactly when the real shell accepts that dialect',
        Effect.fnUntraced(function* ({ binary, source }) {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const [read, run] = yield* Effect.all([Effect.result(shell.parse(source, { dialect: standard[binary] })), installedShell.runShell(binary, source)]);
            assert.strictEqual(Result.match(read, { onSuccess: () => 'read', onFailure: ({ reason }) => reason._tag }), run.exit === 0 ? 'read' : 'Dialect');
        }),
    );

    it.effect.each([
        { source: 'echo "𝄞" "open', completion: '"', reason: { _tag: 'Syntax', offset: Option.some(10), incomplete: true } },
        { source: 'echo )', completion: '', reason: { _tag: 'Syntax', offset: Option.some(5), incomplete: false } },
    ] as const)(
        'reports UTF-16 syntax offset and completeness for $source matching real bash',
        Effect.fnUntraced(function* ({ source, completion, reason }) {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const [error, sourceRun, completed] = yield* Effect.all([Effect.flip(shell.parse(source, { dialect: standard.bash })), installedShell.runShell('bash', source), installedShell.runShell('bash', `${source}${completion}`)]);
            assert.deepStrictEqual(error.reason, reason);
            assert.strictEqual(sourceRun.exit, 2);
            assert.strictEqual(completed.exit === 0, reason.incomplete);
        }),
    );

    it.effect(
        'reads the calls of an unfinished script past the tokens it may miss',
        Effect.fnUntraced(function* () {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const source = 'if rec a; then rec b';
            const [script, { records }] = yield* Effect.all([shell.parse(source, { dialect: standard.bash, recoverErrors: 1 }), installedShell.runShell('bash', `${source}; fi`)]);
            const calls = yield* script.invocations;
            assert.deepStrictEqual(
                calls.map(Struct.get('args')),
                records.map(({ args }) => Option.some(args)),
            );
        }),
    );

    it.effect(
        'reads a script up to a word that ends it, whatever follows',
        Effect.fnUntraced(function* () {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const head = `x=1\nrec "$x" 'a $$'\n`;
            const stop = '$$';
            const [script, { records }] = yield* Effect.all([shell.parse(`${head}${stop}\nif ( "`, { dialect: standard.bash, stopAt: stop }), installedShell.runShell('bash', head)]);
            const calls = yield* script.invocations;
            assert.strictEqual(script.source, head);
            assert.deepStrictEqual(
                calls.map(Struct.get('args')),
                records.map(({ args }) => Option.some(args)),
            );
        }),
    );

    it.effect.each([
        { name: 'each command in the state the earlier ones left', chunks: ['cd /; x="two', ' words"\nrec "$x" "$PWD" <&-\nif [ "$x"', ' ]; then y=1\n', 'fi\n\n# note\n', 'rec "$y" <&-'], outcomes: ['read', 'read', 'read'] },
        { name: 'past a line it refuses', chunks: ['x=1\n', 'if true\n', 'then )\n', 'rec "$x" <&-\n'], outcomes: ['read', 'Syntax', 'read'] },
        { name: 'up to the command that exits', chunks: ['rec a <&-\n', 'exit 3\n', 'rec b <&-\n'], outcomes: ['read', 'read'] },
        { name: 'an unfinished end as a refusal', chunks: ['rec a <&-\n', 'if rec b <&-'], outcomes: ['read', 'Syntax'] },
    ])(
        'reads $name from a stream as interactive bash does',
        Effect.fnUntraced(function* ({ chunks, outcomes }) {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const input = yield* installedShell.write('input', chunks.join(''));
            const { records } = yield* installedShell.runShell('bash', `${standard.bash.binary} --norc --noediting -i < "$INPUT"`, { INPUT: input });
            const read = shell.parseStream(Stream.fromIterable(chunks), { dialect: standard.bash, cwd: installedShell.workspace });
            const [scripts, again] = yield* Effect.all([Stream.runCollect(read), Stream.runCollect(read)]);
            const calls = yield* Effect.forEach(Array.getSuccesses(scripts), Struct.get('invocations'));
            assert.deepStrictEqual(
                calls.flat().flatMap(({ program, args }) => (program._tag === 'External' ? [args] : [])),
                records.map(({ args }) => Option.some(args)),
            );
            assert.deepStrictEqual(
                [scripts, again].map((results) => results.map(Result.match({ onSuccess: () => 'read', onFailure: ({ reason }) => reason._tag }))),
                [outcomes, outcomes],
            );
        }),
    );

    it.effect(
        'prints a script in its own dialect with its comments, and hides the whole text once any of it was redacted',
        Effect.fnUntraced(function* () {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const [plain, redactedScript] = yield* Effect.all([shell.parse(`if   true;then rec "\${(U)X}"  ;fi # note`, { dialect: standard.zsh }), shell.script(standard.zsh)`if   true;then rec ${Redacted.make('hunter2')}  ;fi`]);
            const [printed, hidden] = yield* Effect.all([plain.format(), redactedScript.format()]);
            const outputs = yield* Effect.forEach([plain, printed, redactedScript, hidden], (script) => Effect.map(installedShell.run(script.argv(), { X: 'two words' }), ({ records }) => records.map(Struct.get('args'))));
            assert.strictEqual(printed.source, `if true; then rec "\${(U)X}"; fi # note\n`);
            assert.strictEqual(hidden.toString(), '<redacted>');
            assert.deepStrictEqual(outputs, [[['TWO WORDS']], [['TWO WORDS']], [['hunter2']], [['hunter2']]]);
        }),
    );

    it.effect(
        'imports under browser condition without node built-ins and parses without timers, microtasks, or fetch',
        Effect.fnUntraced(function* () {
            const [shell, spawner, path, { standard }] = yield* Effect.all([Shell, ChildProcessSpawner.ChildProcessSpawner, Path.Path, InstalledDialects]);
            const source = 'x=1; rec "$x" {a,b} [[ -n $x ]]';
            const entry = yield* path.fromFileUrl(new URL('./browser-load.ts', import.meta.url));
            const subprocess = yield* spawner.spawn(ChildProcess.make(process.execPath, [entry, standard.bash.binary, source], { env: {}, extendEnv: false, stderr: 'inherit' }));
            const [printed, code] = yield* Effect.all([subprocess.stdout.pipe(Stream.decodeText, Stream.mkString), subprocess.exitCode], { concurrency: 'unbounded' });
            assert.strictEqual(code, 0);
            const [{ reached, left, syntax }, read] = yield* Effect.all([Schema.decodeEffect(BrowserLoad)(printed), shell.parse(source, { dialect: standard.bash })]);
            assert.deepStrictEqual(
                reached.filter((url) => url.startsWith('node:')),
                [],
            );
            assertTrue(reached.includes(new URL(shSyntax.exports['.'].browser.default, import.meta.resolve('sh-syntax/package.json')).href));
            assert.deepStrictEqual(left, []);
            assert.deepStrictEqual(syntax, read.tree.syntax);
        }),
    );
});
