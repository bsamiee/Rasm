import { createRequire } from 'node:module';
import { assert, layer } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import type { ShellError } from '@rasm/shell/errors';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import type { Script } from '@rasm/shell/syntax/script';
import { Arbitrary, Array, Effect, Match, Option, Path, Predicate, Redacted, Result, Schema, Stream, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import shSyntax from 'sh-syntax/package.json' with { type: 'json' };
import type { Processor } from 'sh-syntax/sync';
import { InstalledDialects } from '#/installed-dialects';
import { InstalledShell } from '#/installed-shell';

// --- [TYPES] ---------------------------------------------------------------------------

const BrowserLoad = Schema.fromJsonString(Schema.Struct({ reached: Schema.Array(Schema.String), left: Schema.Array(Schema.String), syntax: Schema.Unknown }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const recordStream = <E, R>(source: Stream.Stream<Result.Result<Script, ShellError>, E, R>) =>
    source.pipe(
        Stream.mapEffect(
            Effect.fnUntraced(function* (result: Result.Result<Script, ShellError>) {
                const parsed = Result.mapError(result, ({ reason }) => (reason._tag === 'Syntax' ? Struct.pick(reason, ['_tag', 'incomplete']) : reason));
                return Result.isFailure(parsed)
                    ? [parsed.failure]
                    : (yield* parsed.success.invocations)
                          .filter((call) => call.program._tag === 'External' || call.runs('exit'))
                          .map(({ name, args, stdin }) => ({ program: Option.getOrThrow(name), args: Option.getOrNull(args), input: Match.valueTags(stdin, { Text: ({ text }) => Option.getOrNull(text), Closed: () => '', Inherited: () => '', File: () => null, Piped: () => null }) }));
            }),
        ),
        Stream.runCollect,
        Effect.map((events) => events.flat()),
    );
const recorded = ({ program = 'rec', args, input = '' }: { readonly program?: string; readonly args: readonly string[]; readonly input?: string }) => ({ program, args, input });

const expectText = Effect.fnUntraced(function* (charset: keyof typeof InstalledShell.charsets, command: ReturnType<Script['argv']>, heredoc: Script, body: string, args: readonly string[], input?: string) {
    const { run } = yield* InstalledShell;
    const observed = yield* Effect.forEach([command, heredoc.argv()], (argv) => run(argv, InstalledShell.charsets[charset]), { concurrency: 'unbounded' });
    assert.deepStrictEqual(
        observed.map(({ exit, records }) => [exit, records.map((record) => Struct.pick(record, ['args', 'input']))]),
        [
            [0, [{ args, input: input ?? '' }]],
            [0, [{ args: [], input: `<${body}>\n` }]],
        ],
    );
});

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
const expressions = { content: value, other: value, same: Schema.Boolean };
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
    // --- [INTERPOLATION]

    it.effect.prop(
        'carries shell metacharacters through portable expression sites, heredocs, and argv as exact text',
        { charset: Schema.Literals(Struct.keys(InstalledShell.charsets)), shell: Schema.Literals(['sh', '/bin/sh', 'bash', 'zsh']), ...expressions, list: Arbitrary.array(value, { maxLength: 4 }), form: Schema.Literals([0, 1, 2, 3]), body: heredocBody, operands: Arbitrary.array(value, { maxLength: 3 }) },
        Effect.fnUntraced(function* ({ charset, shell, content, other, same, list, form, body, operands }) {
            const installed = yield* InstalledDialects;
            const script = installed.shell.script(installed[charset][shell]);
            const right = same ? content : other;
            const [command, heredoc, binary] = yield* Effect.all([
                script`case ${content} in ${right}) v=same;; *) v=apart;; esac; rec "$v" ${content} "<${content}>" '<${content}>' "$(printf %s ${content})" "$(printf %s '<${content}>')" first ${list} last "$0" "$@"`,
                script(...heredocs[form].source(body)),
                installed.installedShell.locate(shell),
            ]);
            const args = [content === right ? 'same' : 'apart', content, `<${content}>`, `<${content}>`, content.replace(/(?<!\n)\n+$/v, ''), `<${content}>`, 'first', ...list, 'last', binary, ...operands, 'kept'];
            yield* expectText(charset, command.argv(...operands, Redacted.make('kept')), heredoc, body, args);
        }),
        { arbitrary: { runs: 80, seed: 2026 } },
    );

    it.effect.prop(
        'carries any value through bash and zsh brace alternatives, here-strings, [[ ]] operands, and ANSI-C heredocs as its exact text',
        { charset: Schema.Literals(Struct.keys(InstalledShell.charsets)), shell: Schema.Literals(['bash', 'zsh']), ...expressions, bare: bareBraceValue, body: heredocBody },
        Effect.fnUntraced(function* ({ charset, shell, content, other, same, bare, body }) {
            const installed = yield* InstalledDialects;
            const script = installed.shell.script(installed[charset][shell]);
            const right = same ? content : other;
            const [command, heredoc] = yield* Effect.all([script`[[ ${content} == ${right} ]] && v=same || v=apart; rec "$v" {x,${content}} {x,${bare}} <<< ${content}`, script(...heredocs[4].source(body))]);
            yield* expectText(charset, command.argv(), heredoc, body, [content === right ? 'same' : 'apart', 'x', content, 'x', bare], `${content}\n`);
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
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const [error, reference] = yield* Effect.all([Effect.flip(shell.script(standard[dialect])(...source(body))), installedShell.runShell(dialect, `rec ${opening}\n${prefix}<${body}>\n${closingComment}${closing}\n`)]);
            assert.deepStrictEqual(error.reason, { _tag: 'Interpolation', expression: 0, kind: 'Delimiter' });
            assert.deepStrictEqual([reference.exit, reference.records.map(Struct.get('input'))], [0, [corrupted]]);
        }),
    );

    it.effect.each([
        { name: 'program word', source: template`${'rec'} a`, args: [['a']] },
        { name: 'program after command wrapper', source: template`command ${'rec'} b`, args: [['b']] },
        { name: 'a flag whose variable name is a separate word', source: template`cmd=printf; "$cmd" ${'-v'} answer %s ready; rec "$answer"`, args: [['ready']] },
        { name: 'program list after assignment', source: template`X=1 ${['rec', 'c']}`, args: [['c']] },
        { name: 'numeric and boolean values', source: template`rec ${-1.5} ${true} ${[0, false]}`, args: [['-1.5', 'true', '0', 'false']] },
        { name: 'whole brace words', source: template`rec {${'1..3'}} {${'a,b'}}`, args: [['{1..3}', '{a,b}']] },
        { name: 'literal regex metacharacter', source: template`[[ xb.y =~ ${'b.'} ]] && rec has; [[ abc =~ ${'b.'} ]] || rec lacks`, args: [['has'], ['lacks']] },
        { name: 'literal text after sh -c in the arguments of another program', source: template`rec sh -c ${'plain text'}`, args: [['sh', '-c', 'plain text']] },
        { name: 'literal placeholder text beside an expression', source: template`rec +expression0_ ${'value'}`, args: [['+expression0_', 'value']] },
        { name: 'even trailing backslashes before an expression', source: template`rec "\\\\${'v'}"`, args: [[String.raw`\v`]] },
    ])(
        'preserves $name in bash',
        Effect.fnUntraced(function* ({ source, args }) {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const script = yield* shell.script(standard.bash)(...source);
            const run = yield* installedShell.run(script.argv());
            assert.deepStrictEqual([run.exit, run.records.map(Struct.get('args'))], [0, args]);
        }),
    );

    it.effect.each([
        { name: 'global alias', startup: 'alias -g G=mid', source: template`rec ${'G'} ${['G']}`, raw: 'rec G G', actual: ['G', 'G'], unquoted: ['mid', 'mid'] },
        { name: 'command-position alias', startup: `alias rec='rec expanded'`, source: template`${'rec'} a`, raw: 'rec a', actual: ['a'], unquoted: ['expanded', 'a'] },
        { name: 'ignored braces', startup: 'setopt ignorebraces', source: template`rec {${'1..3'}}`, raw: 'rec {1..3}', actual: ['{1..3}'], unquoted: ['{1..3}'] },
    ])(
        'preserves $name under zsh startup options',
        Effect.fnUntraced(function* ({ startup, source, raw, actual, unquoted }) {
            const { shell, installedShell, start } = yield* InstalledDialects;
            const { dialect, environment } = yield* start('zsh', { startup });
            const script = yield* shell.script(dialect)(...source);
            const [carried, direct] = yield* Effect.all([installedShell.run(script.argv(), environment), installedShell.runShell('zsh', raw, environment)]);
            assert.deepStrictEqual(
                [carried, direct].map(({ exit, records }) => [exit, records.map(Struct.get('args'))]),
                [
                    [0, [actual]],
                    [0, [unquoted]],
                ],
            );
        }),
    );

    it.effect.each(['/bin/sh', 'bash', 'dash', 'zsh'] as const)(
        'preserves braces inside quotes nested in a command substitution when %s treats them literally',
        Effect.fnUntraced(function* (shell) {
            const {
                shell: { script },
                installedShell,
                standard,
            } = yield* InstalledDialects;
            const dialect = standard[shell];
            const [nested, outside, reference] = yield* Effect.all([Effect.result(script(dialect)`rec "$(printf %s "<${'{,}'}>")"`), script(dialect)`rec "$(printf %s ${'{,}'})"`, installedShell.run([dialect.binary, '-c', 'rec "$(printf %s "<{,}>")"'])]);
            const observed = ({ exit, records }: typeof reference) => ({ exit, args: records.map(Struct.get('args')) });
            const [quoted, bare] = yield* Effect.all([Result.match(nested, { onSuccess: (command) => Effect.map(installedShell.run(command.argv()), observed), onFailure: ({ reason }) => Effect.succeed(reason) }), Effect.map(installedShell.run(outside.argv()), observed)]);
            const literal = { exit: 0, args: [['<{,}>']] };
            const expanded = { exit: 0, args: [['<>', '<>']] };
            const preservesQuotes = reference.records[0]?.args.length === 1;
            assert.deepStrictEqual([observed(reference), quoted, bare], [preservesQuotes ? literal : expanded, preservesQuotes ? literal : { _tag: 'Interpolation', expression: 0, kind: 'Braces' }, { exit: 0, args: [['{,}']] }]);
        }),
    );

    it.effect(
        'refuses braces in command quotes when the dialect expands them',
        Effect.fnUntraced(function* () {
            const { script } = yield* Shell;
            const bash = Dialect.of('bash');
            const { reason } = yield* Effect.flip(script(new Dialect({ ...bash, features: bash.features.difference(new Set(['commandQuotes'])) }))`rec "$(printf %s "<${'{,}'}>")"`);
            assert.deepStrictEqual(reason, { _tag: 'Interpolation', expression: 0, kind: 'Braces' });
        }),
    );

    // --- [REFUSALS]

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
        { name: 'delimiter in nested substitution', dialect: 'bash', source: template`rec <<EOF\n$(printf %s ${'a\nEOF\nb'})\nEOF\n`, reason: { _tag: 'Interpolation', expression: 0, kind: 'Delimiter' } },
        { name: 'leading tab in nested substitution', dialect: 'bash', source: template`rec <<-EOF\n\t$(printf %s ${'a\n\tb'})\n\tEOF\n`, reason: { _tag: 'Interpolation', expression: 0, kind: 'Delimiter' } },
        { name: 'NUL byte value', dialect: 'bash', source: template`rec ${'a\0b'}`, reason: { _tag: 'Interpolation', expression: 0, kind: 'Value' } },
        { name: 'invalid escape before expression', dialect: 'bash', source: template`rec \u00ZZ ${'v'}`, reason: { _tag: 'Interpolation', expression: 0, kind: 'Escape' } },
        { name: 'invalid escape after expression', dialect: 'zsh', source: template`rec ${'v'} \u`, reason: { _tag: 'Interpolation', expression: 1, kind: 'Escape' } },
        { name: 'bash syntax under dash', dialect: 'dash', source: template`[[ -n ${'v'} ]]`, reason: { _tag: 'Dialect' } },
        { name: 'syntax error offset after stripped placeholder', dialect: 'bash', source: template`rec ${'value'} "open`, reason: { _tag: 'Syntax', offset: Option.some(5), incomplete: true } },
    ] as const)(
        '$dialect refuses $name',
        Effect.fnUntraced(function* (test) {
            const { dialect, source } = test;
            const { shell, standard } = yield* InstalledDialects;
            const error = yield* Effect.flip(shell.script(standard[dialect])(...source));
            assert.deepStrictEqual(error.reason, 'reason' in test ? test.reason : { _tag: 'Interpolation', expression: 0, kind: 'Position' });
        }),
    );

    // --- [SPLICING]

    it.effect.each<{ readonly name: string; readonly source: Parameters<typeof template>; readonly type: 'Word' | 'ParamExp'; readonly splice: (node: Parameters<typeof template>[1]) => Parameters<typeof template>; readonly args: readonly string[]; readonly display: string }>([
        { name: 'an argument with its quoting and expansion', source: template`rec "$X"`, type: 'Word', splice: (node) => template`rec before ${node} after`, args: ['before', 'two words', 'after'], display: 'rec before "$X" after' },
        { name: 'a parameter beside text', source: template`rec prefix$X`, type: 'ParamExp', splice: (node) => template`rec "${'a'}" ${node}`, args: ['a', 'two', 'words'], display: 'rec "a" $X' },
        { name: 'a redacted argument with its label', source: template`rec ${Redacted.make('two words', { label: 'example' })}`, type: 'Word', splice: (node) => template`rec ${node} visible`, args: ['two words', 'visible'], display: 'rec <redacted:example> visible' },
    ])(
        'splices $name from its own script',
        Effect.fnUntraced(function* ({ source, type, splice, args, display }) {
            const { shell, installedShell, standard } = yield* InstalledDialects;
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
            const { shell, standard } = yield* InstalledDialects;
            const [origin, other] = yield* Effect.all([shell.parse(source, { dialect: standard.bash }), shell.parse('rec two', { dialect: standard.bash })]);
            const { reason } = yield* Effect.flip(shell.script({ origin, other, dialect: standard.bash }[into])(...splice(Option.getOrThrow(Array.last(origin.tree.nodes('Word'))))));
            assert.deepStrictEqual(reason, { _tag: 'Interpolation', expression: 0, kind });
        }),
    );

    // --- [PARSING]

    it.effect(
        'keeps the CommonJS parser cause and its UTF-16 syntax position',
        Effect.fnUntraced(function* () {
            const module = Schema.Struct({ processor: Schema.declare((input: unknown): input is Processor => Predicate.isFunction(input)) });
            const shell = yield* Shell.make(yield* Schema.decodeUnknownEffect(module)(createRequire(import.meta.url)('sh-syntax/sync')));
            const error = yield* Effect.flip(shell.parse('echo "𝄞" "open', { dialect: Dialect.of('bash') }));
            assert.deepStrictEqual(error.reason, { _tag: 'Syntax', offset: Option.some(10), incomplete: true });
            assert.instanceOf(error.cause, SyntaxError);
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
            const { shell, installedShell, standard } = yield* InstalledDialects;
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
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const [error, sourceRun, completed] = yield* Effect.all([Effect.flip(shell.parse(source, { dialect: standard.bash })), installedShell.runShell('bash', source), installedShell.runShell('bash', `${source}${completion}`)]);
            assert.deepStrictEqual([error.reason, sourceRun.exit, completed.exit === 0], [reason, 2, reason.incomplete]);
        }),
    );

    it.effect.each([
        { name: 'recovers a missing terminator', prefix: 'if rec a; then rec b', suffix: '', completion: '; fi', request: { recoverErrors: 1 } },
        { name: 'stops at an unquoted word', prefix: `x=1\nrec "$x" 'a $$'\n`, suffix: '$$\nif ( "', completion: '', request: { stopAt: '$$' } },
    ])(
        '$name and resolves the same calls as Bash',
        Effect.fnUntraced(function* ({ prefix, suffix, completion, request }) {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const [script, { records, exit }] = yield* Effect.all([shell.parse(prefix + suffix, { dialect: standard.bash, ...request }), installedShell.runShell('bash', prefix + completion)]);
            const calls = yield* script.invocations;
            assert.deepStrictEqual([script.source, exit, calls.map(Struct.get('args'))], [prefix, 0, records.map(({ args }) => Option.some(args))]);
        }),
    );

    // --- [STREAMS]

    it.effect(
        'keeps commands and scope on both sides of a dialect error in one POSIX chunk',
        Effect.fnUntraced(function* () {
            const { shell, standard } = yield* InstalledDialects;
            const chunk = 'value=ready\nrec "before $value"\n[[ -n x ]]\nrec "after $value"\n';
            const events = yield* shell.parseStream(Stream.succeed(chunk), { dialect: standard.dash }).pipe(recordStream);
            assert.deepStrictEqual(events, [recorded({ args: ['before ready'] }), { _tag: 'Dialect' }, recorded({ args: ['after ready'] })]);
        }),
    );

    it.effect.each([
        { name: 'state through a multiline compound command', chunks: ['rec "${x-unset}" <&-\ncd /; x="é \uD834', '\uDD1E words"\nrec "$x" "$PWD" <&-\nif [ "$x"', ' ]; then y=1\n', 'fi\n\n# note\n', 'rec "$y" <&-'], commands: 3, error: undefined },
        { name: 'a split append followed by a conditional source', chunks: ['echo "rec created <&-" >plan\n', 'echo "rec appended <&-" >>pl', 'an\nif [ -e absent ]; then echo "rec lost <&-" >plan; false; else :; fi && . ./plan\n'], commands: 2, error: undefined },
        { name: 'past a malformed compound command', chunks: ['x=1\n', 'if true\n', 'then )\n', 'rec "$x" <&-\n'], commands: 1, error: { _tag: 'Syntax' as const, incomplete: false, after: 0 } },
        {
            name: 'through an exec duplicate across a malformed line and a descriptor close',
            chunks: ["exec 3<<<$'first\\nsecond' 4<&3\nread -r -u3 value\n", 'rec "before $value" <&-\nread -r -u4 discarded; )\nexec 3<&-\n', 'read -r value <&4\nrec "after $value" <&-\n', 'read -r -u4 value\nrec "end $?" <&-'],
            commands: 3,
            error: { _tag: 'Syntax' as const, incomplete: false, after: 1 },
        },
        { name: 'an unfinished command at EOF', chunks: ['rec a <&-\n', 'if rec b <&-'], commands: 1, error: { _tag: 'Syntax' as const, incomplete: true, after: 1 } },
    ])(
        'reads $name as interactive bash does on independent subscriptions',
        Effect.fnUntraced(function* ({ chunks, commands, error }) {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const input = yield* installedShell.write('input', chunks.join(''));
            const { records } = yield* installedShell.runShell('bash', `${standard.bash.binary} --norc --noediting -i < "$INPUT"`, { INPUT: input });
            assert.lengthOf(records, commands);
            const source = Stream.fromIterable(chunks).pipe(Stream.tap(() => Effect.yieldNow));
            const replay = shell.parseStream(source, { dialect: standard.bash, cwd: installedShell.workspace }).pipe(recordStream);
            const runs = yield* Effect.all([replay, replay], { concurrency: 'unbounded' });
            const calls = records.map(recorded);
            const expected = error === undefined ? calls : [...calls.slice(0, error.after), Struct.pick(error, ['_tag', 'incomplete']), ...calls.slice(error.after)];
            assert.deepStrictEqual(runs, [expected, expected]);
        }),
    );

    it.effect(
        'preserves source, arguments, and heredoc input at every UTF-16 split of a script with an escaped newline',
        Effect.fnUntraced(function* () {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const source = 'x=é\nrec join\\\ned "${x}" <<EOF\n𝄞 $x\nEOF\nrec "$x"';
            const { exit, records } = yield* installedShell.runShell('bash', source);
            assert.strictEqual(exit, 0);
            const expected = records.map(recorded);
            yield* Effect.forEach(
                Array.range(0, source.length),
                Effect.fnUntraced(function* (split) {
                    const results = yield* shell.parseStream(Stream.make(source.slice(0, split), source.slice(split)), { dialect: standard.bash }).pipe(Stream.runCollect);
                    const events = yield* recordStream(Stream.fromIterable(results));
                    const text = Array.getSuccesses(results).map(Struct.get('source')).join('');
                    assert.deepStrictEqual({ text, events }, { text: source, events: expected }, `split at UTF-16 offset ${split}`);
                }),
                { discard: true },
            );
        }),
    );

    it.effect.each([
        { name: 'an exit with a backslash inside its trailing comment', chunks: ['exit 3 # note\\\n'], request: {}, calls: [{ program: 'exit', args: ['3'] }] },
        { name: 'an exit after a failed substitution followed by malformed source', chunks: ['rec before\nignored=$(false) || ex', 'it 3\n)\nrec unreachable\n'], request: {}, calls: [{ args: ['before'] }, { program: 'exit', args: ['3'] }] },
        { name: 'a split stop word after a heredoc and comment', chunks: ['rec <<EOF\nSTOP\nEOF\n# STOP\nST', 'OP\nrec unreachable'], request: { stopAt: 'STOP' }, calls: [{ args: [], input: 'STOP\n' }] },
        { name: 'a split stop word after a quoted lookalike', chunks: ["rec 'é $$'\n$", '$stop\nif "broken'], request: { stopAt: '$$' }, calls: [{ args: ['é $$'] }] },
    ])(
        'stops pulling at $name',
        Effect.fnUntraced(function* ({ chunks, request, calls }) {
            const { shell, standard } = yield* InstalledDialects;
            const source = Stream.fromIterable(chunks).pipe(Stream.concat(Stream.fail('read past cutoff')));
            const events = yield* shell.parseStream(source, { dialect: standard.bash, ...request }).pipe(recordStream);
            assert.deepStrictEqual(events, calls.map(recorded));
        }),
    );

    it.effect(
        'applies the recovery budget when the stream ends inside a compound command',
        Effect.fnUntraced(function* () {
            const { shell, standard } = yield* InstalledDialects;
            const chunks = Stream.make('if rec ready; then\n', 'rec recovered');
            const [strict, recovery] = yield* Effect.forEach([0, 1] as const, (recoverErrors) => shell.parseStream(chunks, { dialect: standard.bash, recoverErrors }).pipe(recordStream));
            assert.deepStrictEqual(strict, [{ _tag: 'Syntax', incomplete: true }]);
            assert.deepStrictEqual(
                recovery,
                ['ready', 'recovered'].map((arg) => recorded({ args: [arg] })),
            );
        }),
    );

    // --- [FORMATTING]

    it.effect(
        'prints a script in its own dialect with its comments, and hides the whole text once any of it was redacted',
        Effect.fnUntraced(function* () {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const [plain, redactedScript] = yield* Effect.all([shell.parse(`if   true;then rec "\${(U)X}"  ;fi # note`, { dialect: standard.zsh }), shell.script(standard.zsh)`if   true;then rec ${Redacted.make('hunter2')}  ;fi`]);
            const [printed, hidden] = yield* Effect.all([plain.format(), redactedScript.format()]);
            const outputs = yield* Effect.forEach([plain, printed, redactedScript, hidden], (script) => Effect.map(installedShell.run(script.argv(), { X: 'two words' }), ({ records }) => records.map(Struct.get('args'))));
            assert.strictEqual(printed.source, `if true; then rec "\${(U)X}"; fi # note\n`);
            assert.strictEqual(hidden.toString(), '<redacted>');
            assert.deepStrictEqual(outputs, [[['TWO WORDS']], [['TWO WORDS']], [['hunter2']], [['hunter2']]]);
        }),
    );

    // --- [BROWSER]

    it.effect(
        'imports under browser condition without node built-ins and parses without timers, microtasks, or fetch',
        Effect.fnUntraced(function* () {
            const [{ shell, standard }, spawner, path] = yield* Effect.all([InstalledDialects, ChildProcessSpawner.ChildProcessSpawner, Path.Path]);
            const source = 'x=1; rec "$x" {a,b} [[ -n $x ]]';
            const entry = yield* path.fromFileUrl(new URL('./browser-load.ts', import.meta.url));
            const subprocess = yield* spawner.spawn(ChildProcess.make(process.execPath, [entry, standard.bash.binary, source], { env: {}, extendEnv: false, stderr: 'inherit' }));
            const [printed, code] = yield* Effect.all([subprocess.stdout.pipe(Stream.decodeText, Stream.mkString), subprocess.exitCode], { concurrency: 'unbounded' });
            assert.strictEqual(code, 0);
            const [{ reached, left, syntax }, read] = yield* Effect.all([Schema.decodeEffect(BrowserLoad)(printed), shell.parse(source, { dialect: standard.bash })]);
            assert.isEmpty(reached.filter((url) => url.startsWith('node:')));
            assertTrue(reached.includes(new URL(shSyntax.exports['.'].browser.default, import.meta.resolve('sh-syntax/package.json')).href));
            assert.deepStrictEqual(left, []);
            assert.deepStrictEqual(syntax, read.tree.syntax);
        }),
    );
});
