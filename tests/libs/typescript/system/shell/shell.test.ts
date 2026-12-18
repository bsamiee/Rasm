import { assert, layer } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { Shell } from '@rasm/shell/shell';
import { Arbitrary, Array, Effect, Layer, Option, Path, Redacted, Result, Schema, Stream, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import shSyntax from 'sh-syntax/package.json' with { type: 'json' };
import { InstalledDialects } from '#/installed-dialects';
import { RealShell } from '#/real-shell';

// --- [TYPES] ---------------------------------------------------------------------------

type Template = ReturnType<Shell['Service']['script']>;

// --- [MODELS] --------------------------------------------------------------------------

const BrowserLoad = Schema.fromJsonString(Schema.Struct({ reached: Schema.Array(Schema.String), left: Schema.Array(Schema.String), syntax: Schema.Unknown }));
const unit = Arbitrary.schema(
    Schema.Union([
        Schema.Literals(["'", '"', '$', '`', '\\', '\n', '\nEOF\n', 'EOF', ' ', '\t', '\n\t', '*', '?', '[', ']', '~', '!', '{', '}', ',', '..', '#', ';', '&', '|', '<', '>', '(', ')', '=', '-', '+', '%', '^', 'a', 'é', '𝄞', `\${x}`, '\\\n', 'y=1']),
        Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(1)),
    ]).check(Schema.makeFilter((text) => !text.includes('\0') && text.isWellFormed())),
);
const value = Arbitrary.map(Arbitrary.array(unit, { maxLength: 12 }), (units) => units.join(''));
const heredocBody = Arbitrary.filter(value, (text) => !`<${text}>`.split('\n').some((line) => line === 'EOF' || line.startsWith('\t')));
const bareBraceValue = Arbitrary.map(Arbitrary.array(Arbitrary.schema(Schema.Literals([',', '..', '.', 'a', '1', '-', '+', '/', '@', ':', '_'])), { maxLength: 6 }), (units) => units.join(''));
const heredocs = [
    { opening: "<<'EOF'", closing: 'EOF', prefix: '', build: (script: Template, held: string) => script`rec <<'EOF'\n<${held}>\nEOF\n` },
    { opening: '<<EOF', closing: 'EOF', prefix: '', build: (script: Template, held: string) => script`rec <<EOF\n<${held}>\nEOF\n` },
    { opening: "<<-'EOF'", closing: '\tEOF', prefix: '\t', build: (script: Template, held: string) => script`rec <<-'EOF'\n\t<${held}>\n\tEOF\n` },
    { opening: '<<-EOF', closing: '\tEOF', prefix: '\t', build: (script: Template, held: string) => script`rec <<-EOF\n\t<${held}>\n\tEOF\n` },
    { opening: "<<$'EOF'", closing: 'EOF', prefix: '', build: (script: Template, held: string) => script`rec <<$'EOF'\n<${held}>\nEOF\n` },
] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.effectContext(InstalledDialects.open), { excludeTestServices: true })('shell', (it) => {
    it.effect.prop(
        'carries any value through portable hole sites, heredocs, and argv as its exact text, refusing nested command-substitution braces only when the dialect expands them',
        {
            charset: Schema.Literals(Struct.keys(RealShell.charsets)),
            shell: Schema.Literals(['sh', '/bin/sh', 'bash', 'zsh']),
            held: value,
            other: value,
            same: Schema.Boolean,
            list: Arbitrary.array(value, { maxLength: 4 }),
            form: Schema.Literals([0, 1, 2, 3]),
            body: heredocBody,
            operands: Arbitrary.array(value, { maxLength: 3 }),
        },
        Effect.fnUntraced(function* ({ charset, shell, held, other, same, list, form, body, operands }) {
            const [{ script }, realShell, { localized }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const dialect = localized[charset][shell];
            const right = same ? held : other;
            const [attempt, heredoc, binary] = yield* Effect.all([
                Effect.result(script(dialect)`case ${held} in ${right}) v=same;; *) v=apart;; esac; rec "$v" ${held} "<${held}>" '<${held}>' "$(printf %s ${held})" "$(printf %s "<${held}>")" "$(printf %s '<${held}>')" first ${list} last "$0" "$@"`),
                heredocs[form].build(script(dialect), body),
                realShell.locate(shell),
            ]);
            const written = realShell.run(heredoc.argv(), RealShell.charsets[charset]);
            const executions = Result.match(attempt, { onFailure: () => [written], onSuccess: (built) => [realShell.run(built.argv(...operands, Redacted.make('kept')), RealShell.charsets[charset]), written] });
            const ran = yield* Effect.all(executions, { concurrency: 'unbounded' });
            assert.deepStrictEqual(
                [Result.match(attempt, { onFailure: ({ reason }) => [reason, dialect.supports('commandQuotes'), held.includes('{') && held.includes('}')], onSuccess: () => [] }), ran.flatMap(Struct.get('records')).map(Struct.pick(['args', 'input']))],
                [
                    Result.isFailure(attempt) ? [{ _tag: 'Construction', hole: 6, kind: 'Braces' }, false, true] : [],
                    [...(Result.isSuccess(attempt) ? [{ args: [held === right ? 'same' : 'apart', held, `<${held}>`, `<${held}>`, held.replace(/(?<!\n)\n+$/v, ''), `<${held}>`, `<${held}>`, 'first', ...list, 'last', binary, ...operands, 'kept'], input: '' }] : []), { args: [], input: `<${body}>\n` }],
                ],
            );
        }),
        { arbitrary: { runs: 80, seed: 2026 } },
    );

    it.effect.prop(
        'carries any value through bash and zsh brace alternatives, here-strings, [[ ]] operands, and ANSI-C heredocs as its exact text',
        { charset: Schema.Literals(Struct.keys(RealShell.charsets)), shell: Schema.Literals(['bash', 'zsh']), held: value, other: value, same: Schema.Boolean, bare: bareBraceValue, body: heredocBody },
        Effect.fnUntraced(function* ({ charset, shell, held, other, same, bare, body }) {
            const [{ script }, realShell, { localized }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const dialect = localized[charset][shell];
            const right = same ? held : other;
            const [built, heredoc] = yield* Effect.all([script(dialect)`[[ ${held} == ${right} ]] && v=same || v=apart; rec "$v" {x,${held}} {x,${bare}} <<< ${held}`, heredocs[4].build(script(dialect), body)]);
            const ran = yield* Effect.all([realShell.run(built.argv(), RealShell.charsets[charset]), realShell.run(heredoc.argv(), RealShell.charsets[charset])], { concurrency: 'unbounded' });
            assert.deepStrictEqual(ran.flatMap(Struct.get('records')).map(Struct.pick(['args', 'input'])), [
                { args: [held === right ? 'same' : 'apart', 'x', held, 'x', bare], input: `${held}\n` },
                { args: [], input: `<${body}>\n` },
            ]);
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
        Effect.fnUntraced(function* ({ dialect, opening, closing, prefix, body, corrupted, closingComment, build }) {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const [error, reference] = yield* Effect.all([Effect.flip(build(shell.script(named[dialect]), body)), realShell.runShell(dialect, `rec ${opening}\n${prefix}<${body}>\n${closingComment}${closing}\n`)]);
            assert.deepStrictEqual(error.reason, { _tag: 'Construction', hole: 0, kind: 'Delimiter' });
            assert.strictEqual(reference.exit, 0);
            assert.deepStrictEqual(reference.records.map(Struct.get('input')), [corrupted]);
        }),
    );

    it.effect.each([
        { name: 'program word', build: (script: Template) => script`${'rec'} a`, args: () => [['a']] },
        { name: 'program after command wrapper', build: (script: Template) => script`command ${'rec'} b`, args: () => [['b']] },
        { name: 'program list after assignment', build: (script: Template) => script`X=1 ${['rec', 'c']}`, args: () => [['c']] },
        { name: 'numeric and boolean values', build: (script: Template) => script`rec ${-1.5} ${true} ${[0, false]}`, args: () => [['-1.5', 'true', '0', 'false']] },
        { name: 'whole brace words', build: (script: Template) => script`rec {${'1..3'}} {${'a,b'}}`, args: () => [['{1..3}', '{a,b}']] },
        { name: 'literal regex metacharacter', build: (script: Template) => script`[[ xb.y =~ ${'b.'} ]] && rec has; [[ abc =~ ${'b.'} ]] || rec lacks`, args: () => [['has'], ['lacks']] },
        { name: 'argument after words naming a shell', build: (script: Template) => script`rec sh "$0" ${'plain text'}`, args: (binary: string) => [['sh', binary, 'plain text']] },
        { name: 'literal placeholder text beside a hole', build: (script: Template) => script`rec +hole0_ ${'value'}`, args: () => [['+hole0_', 'value']] },
        { name: 'even trailing backslashes before a hole', build: (script: Template) => script`rec "\\\\${'v'}"`, args: () => [[String.raw`\v`]] },
    ])(
        'preserves $name in bash',
        Effect.fnUntraced(function* ({ build, args }) {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const built = yield* build(shell.script(named.bash));
            const ran = yield* realShell.run(built.argv());
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), args(named.bash.binary));
        }),
    );

    it.effect.each([
        { name: 'global alias', startup: 'alias -g G=mid', build: (script: Template) => script`rec ${'G'} ${['G']}`, raw: 'rec G G', actual: ['G', 'G'], unquoted: ['mid', 'mid'] },
        { name: 'command-position alias', startup: `alias rec='rec expanded'`, build: (script: Template) => script`${'rec'} a`, raw: 'rec a', actual: ['a'], unquoted: ['expanded', 'a'] },
        { name: 'ignored braces', startup: 'setopt ignorebraces', build: (script: Template) => script`rec {${'1..3'}}`, raw: 'rec {1..3}', actual: ['{1..3}'], unquoted: ['{1..3}'] },
    ])(
        'preserves $name under zsh startup options',
        Effect.fnUntraced(function* ({ startup, build, raw, actual, unquoted }) {
            const [shell, realShell, { probe }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const environment = { ZDOTDIR: yield* realShell.writeZshenv(startup) };
            const dialect = yield* probe('zsh', environment);
            const built = yield* build(shell.script(dialect));
            const [carried, direct] = yield* Effect.all([realShell.run(built.argv(), environment), realShell.runShell('zsh', raw, environment)]);
            assert.strictEqual(carried.exit, 0);
            assert.strictEqual(direct.exit, 0);
            assert.deepStrictEqual(carried.records.map(Struct.get('args')), [actual]);
            assert.deepStrictEqual(direct.records.map(Struct.get('args')), [unquoted]);
        }),
    );

    it.effect.each(['/bin/sh', 'bash', 'dash'] as const)(
        'refuses braces inside quotes nested in a command substitution exactly when %s brace-expands them',
        Effect.fnUntraced(function* (shell) {
            const [{ script }, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const dialect = named[shell];
            const [refused, outside, { records }] = yield* Effect.all([
                Effect.match(script(dialect)`rec "$(printf %s "<${'{,}'}>")"`, { onSuccess: () => Option.none(), onFailure: ({ reason }) => Option.some(reason) }),
                script(dialect)`rec "$(printf %s ${'{,}'})"`,
                realShell.run([dialect.binary, '-c', 'rec "$(printf %s "<{,}>")"']),
            ]);
            const carried = yield* realShell.run(outside.argv());
            assert.deepStrictEqual([refused, records.map(({ args }) => args), carried.records.map(({ args }) => args)], [...(dialect.supports('commandQuotes') ? [Option.none(), [['<{,}>']]] : [Option.some({ _tag: 'Construction', hole: 0, kind: 'Braces' }), [['<>', '<>']]]), [['{,}']]]);
        }),
    );

    it.effect.each([
        { name: 'binary arithmetic test', dialect: 'bash', build: (script: Template) => script`[[ ${'3'} -eq 1 ]]`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'unary variable test', dialect: 'bash', build: (script: Template) => script`[[ -v ${'name'} ]]`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'test variable flag', dialect: 'bash', build: (script: Template) => script`test -v ${'name'}`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'attached printf variable flag', dialect: 'bash', build: (script: Template) => script`printf -v${'name'} x`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'read variable operand', dialect: 'bash', build: (script: Template) => script`read ${'name'} <<< x`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'array declaration', dialect: 'bash', build: (script: Template) => script`declare -a x=${'(1 2)'}`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'eval operand', dialect: 'bash', build: (script: Template) => script`eval ${':'}`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'command-qualified eval', dialect: 'bash', build: (script: Template) => script`command eval ${':'}`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'eval inside substitution', dialect: 'bash', build: (script: Template) => script`eval "$(printf %s ${':'})"`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'shell -c source operand', dialect: 'bash', build: (script: Template) => script`/bin/sh -c ${':'}`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'coprocess name', dialect: 'bash', build: (script: Template) => script`coproc ${'a b'} { :; }; wait`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'delimiter in nested substitution', dialect: 'bash', build: (script: Template) => script`rec <<EOF\n$(printf %s ${'a\nEOF\nb'})\nEOF\n`, reason: { _tag: 'Construction', hole: 0, kind: 'Delimiter' } },
        { name: 'leading tab in nested substitution', dialect: 'bash', build: (script: Template) => script`rec <<-EOF\n\t$(printf %s ${'a\n\tb'})\n\tEOF\n`, reason: { _tag: 'Construction', hole: 0, kind: 'Delimiter' } },
        { name: 'repeat count', dialect: 'zsh', build: (script: Template) => script`repeat ${'3'} do :; done`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'brace range in zsh', dialect: 'zsh', build: (script: Template) => script`rec {${'1..3'}}`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'regex operand in zsh', dialect: 'zsh', build: (script: Template) => script`[[ abc =~ ${'a.c'} ]]`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'arithmetic expansion', dialect: 'bash', build: (script: Template) => script`rec $(( ${'v'} + 1 ))`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'comment', dialect: 'bash', build: (script: Template) => script`rec x # ${'v'}`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'parameter expansion', dialect: 'bash', build: (script: Template) => script`rec \${x:-${'v'}}`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'backquotes', dialect: 'bash', build: (script: Template) => script`rec \`rec ${'v'}\``, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'after dollar sign', dialect: 'bash', build: (script: Template) => script`rec $${'v'}`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'after odd trailing backslash', dialect: 'bash', build: (script: Template) => script`rec "\\${'v'}"`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'heredoc delimiter', dialect: 'bash', build: (script: Template) => script`rec <<${'v'}\nbody\nEOF\n`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'ANSI-C string', dialect: 'bash', build: (script: Template) => script`rec $'${'v'}'`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'array inside double quotes', dialect: 'bash', build: (script: Template) => script`rec "x${['a', 'b']}"`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'array beside quoted text', dialect: 'bash', build: (script: Template) => script`rec "x"${['a', 'b']}`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'array as assignment value', dialect: 'bash', build: (script: Template) => script`X=${['a', 'b']} rec`, reason: { _tag: 'Construction', hole: 0, kind: 'Position' } },
        { name: 'NUL byte value', dialect: 'bash', build: (script: Template) => script`rec ${'a\0b'}`, reason: { _tag: 'Construction', hole: 0, kind: 'Value' } },
        { name: 'invalid escape before hole', dialect: 'bash', build: (script: Template) => script`rec \u00ZZ ${'v'}`, reason: { _tag: 'Construction', hole: 0, kind: 'Escape' } },
        { name: 'invalid escape after hole', dialect: 'zsh', build: (script: Template) => script`rec ${'v'} \u`, reason: { _tag: 'Construction', hole: 1, kind: 'Escape' } },
        { name: 'bash syntax under dash', dialect: 'dash', build: (script: Template) => script`[[ -n ${'v'} ]]`, reason: { _tag: 'Dialect' } },
        { name: 'syntax error offset after stripped placeholder', dialect: 'bash', build: (script: Template) => script`rec ${'value'} "open`, reason: { _tag: 'Syntax', offset: Option.some(5), incomplete: true } },
    ] as const)(
        '$dialect refuses interpolation at $name as $reason._tag',
        Effect.fnUntraced(function* ({ dialect, build, reason }) {
            const [shell, { named }] = yield* Effect.all([Shell, InstalledDialects]);
            const error = yield* Effect.flip(build(shell.script(named[dialect])));
            assert.deepStrictEqual(error.reason, reason);
        }),
    );

    it.effect.each([
        {
            name: 'argument Word preserving quoting and expansion',
            origin: (shell: Shell['Service'], dialect: InstalledDialects['Service']['named']['bash']) => shell.read('rec "$X"', { dialect }),
            pick: (tree: Effect.Success<ReturnType<Shell['Service']['read']>>['tree']) => Option.getOrThrow(Array.last(tree.nodes('Word'))),
            splice: (script: Template, node: Parameters<Template>[1]) => script`rec before ${node} after`,
            environment: { X: 'two words' },
            args: [['before', 'two words', 'after']],
            shown: 'rec before "$X" after',
        },
        {
            name: 'parameter WordPart',
            origin: (shell: Shell['Service'], dialect: InstalledDialects['Service']['named']['bash']) => shell.read('rec prefix$X', { dialect }),
            pick: (tree: Effect.Success<ReturnType<Shell['Service']['read']>>['tree']) => Option.getOrThrow(Array.head(tree.nodes('ParamExp'))),
            splice: (script: Template, node: Parameters<Template>[1]) => script`rec ${node}`,
            environment: { X: 'pear' },
            args: [['pear']],
            shown: 'rec $X',
        },
        {
            name: 'redacted Word preserving its label',
            origin: (shell: Shell['Service'], dialect: InstalledDialects['Service']['named']['bash']) => shell.script(dialect)`rec ${Redacted.make('two words', { label: 'example' })}`,
            pick: (tree: Effect.Success<ReturnType<Shell['Service']['read']>>['tree']) => Option.getOrThrow(Array.last(tree.nodes('Word'))),
            splice: (script: Template, node: Parameters<Template>[1]) => script`rec ${node} visible`,
            environment: {},
            args: [['two words', 'visible']],
            shown: 'rec <redacted:example> visible',
        },
    ])(
        'splices $name from its originating Script',
        Effect.fnUntraced(function* ({ origin, pick, splice, environment, args, shown }) {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const source = yield* origin(shell, named.bash);
            const built = yield* splice(shell.script(source), pick(source.tree));
            const ran = yield* realShell.run(built.argv(), environment);
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), args);
            assert.strictEqual(built.toString(), shown);
        }),
    );

    it.effect.each([
        { name: 'AST word without originating Script', run: (shell: Shell['Service'], dialect: InstalledDialects['Service']['named']['bash']) => Effect.flatMap(shell.read('rec old', { dialect }), (origin) => shell.script(dialect)`rec ${Option.getOrThrow(Array.last(origin.tree.nodes('Word')))}`), kind: 'Value' },
        {
            name: 'AST word from a different Script',
            run: (shell: Shell['Service'], dialect: InstalledDialects['Service']['named']['bash']) => Effect.flatMap(Effect.all([shell.read('rec one', { dialect }), shell.read('rec two', { dialect })]), ([first, second]) => shell.script(first)`rec ${Option.getOrThrow(Array.last(second.tree.nodes('Word')))}`),
            kind: 'Value',
        },
        { name: 'non-argument redirect word', run: (shell: Shell['Service'], dialect: InstalledDialects['Service']['named']['bash']) => Effect.flatMap(shell.read('rec > out', { dialect }), (origin) => shell.script(origin)`rec ${Option.getOrThrow(Array.last(origin.tree.nodes('Word')))}`), kind: 'Value' },
        { name: 'AST word in command position', run: (shell: Shell['Service'], dialect: InstalledDialects['Service']['named']['bash']) => Effect.flatMap(shell.read('rec old', { dialect }), (origin) => shell.script(origin)`${Option.getOrThrow(Array.last(origin.tree.nodes('Word')))} a`), kind: 'Position' },
        { name: 'AST word inside double quotes', run: (shell: Shell['Service'], dialect: InstalledDialects['Service']['named']['bash']) => Effect.flatMap(shell.read('rec old', { dialect }), (origin) => shell.script(origin)`rec "${Option.getOrThrow(Array.last(origin.tree.nodes('Word')))}"`), kind: 'Position' },
    ] as const)(
        'refuses splicing $name as $kind',
        Effect.fnUntraced(function* ({ run, kind }) {
            const [shell, { named }] = yield* Effect.all([Shell, InstalledDialects]);
            const error = yield* Effect.flip(run(shell, named.bash));
            assert.deepStrictEqual(error.reason, { _tag: 'Construction', hole: 0, kind });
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
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const [read, ran] = yield* Effect.all([Effect.result(shell.read(source, { dialect: named[binary] })), realShell.runShell(binary, source)]);
            assert.strictEqual(Result.match(read, { onSuccess: () => 'read', onFailure: ({ reason }) => reason._tag }), ran.exit === 0 ? 'read' : 'Dialect');
        }),
    );

    it.effect.each([
        { source: 'echo "𝄞" "open', completion: '"', reason: { _tag: 'Syntax', offset: Option.some(10), incomplete: true } },
        { source: 'echo )', completion: '', reason: { _tag: 'Syntax', offset: Option.some(5), incomplete: false } },
    ] as const)(
        'reports UTF-16 syntax offset and completeness for $source matching real bash',
        Effect.fnUntraced(function* ({ source, completion, reason }) {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const [error, refused, completed] = yield* Effect.all([Effect.flip(shell.read(source, { dialect: named.bash })), realShell.runShell('bash', source), realShell.runShell('bash', `${source}${completion}`)]);
            assert.deepStrictEqual(error.reason, reason);
            assert.notStrictEqual(refused.exit, 0);
            assert.strictEqual(completed.exit === 0, reason.incomplete);
        }),
    );

    it.effect(
        'imports under browser condition without node built-ins and parses without timers, microtasks, or fetch',
        Effect.fnUntraced(function* () {
            const [shell, spawner, path, { named }] = yield* Effect.all([Shell, ChildProcessSpawner.ChildProcessSpawner, Path.Path, InstalledDialects]);
            const source = 'x=1; rec "$x" {a,b} [[ -n $x ]]';
            const entry = yield* path.fromFileUrl(new URL('./module-loads.ts', import.meta.url));
            const subprocess = yield* spawner.spawn(ChildProcess.make(process.execPath, [entry, named.bash.binary, source], { env: {}, extendEnv: false, stderr: 'inherit' }));
            const [printed, code] = yield* Effect.all([subprocess.stdout.pipe(Stream.decodeText, Stream.mkString), subprocess.exitCode], { concurrency: 'unbounded' });
            assert.strictEqual(code, 0);
            const [{ reached, left, syntax }, read] = yield* Effect.all([Schema.decodeEffect(BrowserLoad)(printed), shell.read(source, { dialect: named.bash })]);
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
