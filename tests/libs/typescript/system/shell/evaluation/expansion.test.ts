import { posix } from 'node:path';
import { assert, layer } from '@effect/vitest';
import type { Expansion } from '@rasm/shell/evaluation/expansion';
import { Field } from '@rasm/shell/evaluation/field';
import type { Script } from '@rasm/shell/syntax/script';
import { Arbitrary, Array, Effect, FileSystem, Formatter, Option, Path, Record, Redacted, Schema, Struct } from 'effect';
import { InstalledDialects } from '#/installed-dialects';
import { InstalledShell } from '#/installed-shell';

// --- [OPERATIONS] ----------------------------------------------------------------------

const expandAt = (script: Script, start: number) => script.expand(Option.getOrThrow(Array.findLast(script.tree.nodes('Word'), (word) => script.tree.start(word) === start)));

const shapeOf = ({ failed, fields }: Expansion) =>
    Option.match(failed, {
        onNone: () => {
            const shapes = fields.map(({ text, unmatched, isPattern, prefix, suffix }) => (Option.isSome(text) ? undefined : Option.match(unmatched, { onNone: () => (isPattern ? 'Strings' : { prefix, suffix }), onSome: (paths) => ({ paths }) })));
            return shapes.every((shape) => shape === undefined) ? fields.length : shapes;
        },
        onSome: (origin) => (origin._tag === 'Variable' ? { failed: origin._tag, variable: origin.name } : { failed: origin._tag }),
    });

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [INPUTS]

const anyUnknown = { prefix: '', suffix: '' };

const mixedSeparators = [
    { shell: 'bash', startup: "set -f; IFS=' :'" },
    { shell: 'zsh', startup: "setopt noglob shwordsplit; IFS=' :'" },
];

const positions = {
    Assignment: { before: 'x=', after: '; rec "$x"', ending: undefined },
    Heredoc: { before: 'rec <<EOF\n', after: '\nEOF\n', ending: '' },
    VerbatimHeredoc: { before: "rec <<'EOF'\n", after: '\nEOF\n', ending: '' },
    Operand: { before: 'rec <<< ', after: '', ending: '\n' },
    Pattern: { before: 'case "$subject" in ', after: ') rec true;; *) rec false;; esac', ending: undefined },
    Redirect: { before: ': >', after: ' && rec [!r]*', ending: undefined },
};

const workingDirectory = Field.known('/work/art');

// --- [GENERATORS]

const segment = Arbitrary.schema(Schema.Literals(['a', 'b', 'dir', '.', '..', 'a[1]', 'space name']));
const values = Arbitrary.map(Arbitrary.array(Arbitrary.schema(Schema.Literals(['a', 'b c', ' ', '*', ':', '/', '.txt', '', '\n', '-'])), { maxLength: 3 }), (parts) => parts.join(''));

const words = Arbitrary.map(
    Arbitrary.all([
        Arbitrary.schema(Schema.Literals(['', '~/', '~+/', '~-/', '~root/', '~nosuch/'])),
        Arbitrary.array(
            Arbitrary.schema(
                Schema.Literals([
                    'a',
                    '-',
                    '/',
                    ':',
                    "'a b'",
                    "'*'",
                    "''",
                    '"a b"',
                    '""',
                    String.raw`"\$"`,
                    ...['x', '1', '@', '*'].map((name) => `"\${${name}}"`),
                    '"a${x}b"',
                    ...['x', 'y', 'u', '1', '@', '*', '#', '#x', 'x:-d e', 'u-d', 'x:+p', 'x#a', 'y##*/', 'x/a/b', 'u:?'].map((expression) => `\${${expression}}`),
                    '{a,b}',
                    '{1..3}',
                    '{,c}',
                    '*',
                    '?',
                    '[ab]',
                    '$((1+2))',
                    '$((1/0))',
                    '$((${#x}*2))',
                    String.raw`$'\x41b'`,
                    '=rec',
                    '=nosuch',
                ]),
            ),
            { minLength: 1, maxLength: 4 },
        ),
    ]),
    ([head, rest]) => `${head}${rest.join('')}`,
);

// --- [HARNESS]

const expandBesideRun = Effect.fnUntraced(function* (
    program: string,
    word: string,
    { startup, environment, operands = [], cwd, before = 'rec ', after = '' }: { readonly startup?: string | undefined; readonly environment?: Readonly<Record<string, string>> | undefined; readonly operands?: readonly string[] | undefined; readonly cwd?: string; readonly before?: string; readonly after?: string },
) {
    const { shell, installedShell, start } = yield* InstalledDialects;
    const started = yield* start(program, { startup, environment });
    const { dialect } = started;
    const source = `${before}${word}${after}`;
    const script = yield* shell.parse(source, { dialect, operands, ...(cwd !== undefined && { cwd }) });
    const recorded = yield* installedShell.run([dialect.binary, '-c', source, dialect.binary, ...operands], started.environment, cwd);
    return { dialect, expansion: expandAt(script, before.length), fits: installedShell.fits, ...recorded };
});

const assertArguments = ({ dialect, expansion, records, exit, fits }: Effect.Success<ReturnType<typeof expandBesideRun>>) => {
    const matched = Array.match(records, {
        onEmpty: () => exit !== 0 && Array.isReadonlyArrayNonEmpty(expansion.errors),
        onNonEmpty: ([{ args }, ...later]) =>
            exit === 0 &&
            Array.isReadonlyArrayEmpty(later) &&
            Option.isNone(expansion.failed) &&
            fits(
                expansion.fields.map((field) => ({ field, exact: expansion.exact || Option.isSome(field.text) })),
                args,
            ),
    });
    assert.isTrue(matched, matched ? undefined : Formatter.format({ binary: dialect.binary, fields: expansion.fields, errors: expansion.errors, exit, records }));
};

const fieldOf = Effect.fnUntraced(function* (word: string, startup?: string) {
    const { shell, start } = yield* InstalledDialects;
    const { dialect } = yield* start('bash', { startup });
    const before = 'rec ';
    const expansion = expandAt(yield* shell.parse(before + word, { dialect }), before.length);
    return Option.getOrThrow(Array.head(expansion.fields));
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(InstalledDialects.layer, { excludeTestServices: true })('expansion', (it) => {
    // --- [ARGUMENTS]

    it.effect.each<
        { readonly shell?: string; readonly word: string; readonly shape?: ReturnType<typeof shapeOf>; readonly exact?: boolean; readonly unsupported?: { readonly feature: Parameters<Script['dialect']['supports']>[0]; readonly shape?: ReturnType<typeof shapeOf>; readonly exact?: boolean } } & Parameters<
            typeof expandBesideRun
        >[2]
    >([
        { word: '"$((0 && (skipped=8))):${skipped-unset}:$((1 || (ignored=9))):${ignored-unset}"' },
        { word: '"$((1 ? (chosen=4) : (skipped=8))):$chosen:${skipped-unset}:$((chosen++)):$chosen:$((++chosen)):$chosen"' },
        { word: '"$((0 && ${expanded:=7})):${expanded-unset}"' },
        { shell: 'zsh', word: '"$((1 ? (chosen=4) : ${expanded:=7})):$chosen:${expanded-unset}"' },
        { word: '"$((counter=4)):$(((counter=7) + $counter + counter)):$counter"' },
        { shell: 'zsh', word: '"$((state=9)):$((state||=(ignored=8))):$state:${ignored-unset}"' },
        ...['bash', 'zsh'].flatMap((shell) => [
            { shell, word: '$x', environment: { x: 'a b' } },
            { shell, word: '"${x///R}"', environment: { x: 'abcb' } },
            { shell, word: '$@', operands: ['a b', '', 'c'] },
            { shell, word: '"${@:-x}"', operands: [''] },
            { shell, word: '"${@-x}"' },
            { shell, word: '"${u:-"{a,b}"}"' },
            { shell, word: '{,c}' },
            { shell, word: '{a..e..2}' },
        ]),
        ...[{ word: '"$@"' }, { word: '"L$@R:$*"' }, { word: '"L$@R:$*"', startup: 'IFS=:' }, { word: '"${@: -4}"' }, ...['"${@: -4}"', '"${@: -5:1}"', '"${@:0:1}"', '"${@:1:-1}"'].map((word) => ({ shell: 'zsh', word }))].map((row) => ({ ...row, operands: ['an a', '', 'bc'] })),
        ...[{ startup: "IFS=' :'" }, { startup: "IFS=''" }, { shell: 'zsh', startup: "IFS=' :'; setopt shwordsplit" }].map((options) => ({ ...options, word: 'L${x}R', environment: { x: ': a :: b: ' } })),
        ...mixedSeparators.map((options) => ({ ...options, word: 'L${x}${y}R', environment: { x: '*', y: '' } })),
        { word: '"${x/b/$replacement}:${x/b/"$replacement"}:${x//b/<&>}"', environment: { x: 'abcb', replacement: String.raw`\&` } },
        { word: '"${x/b/$escape&}:${x/b/$escape$escape&}"', environment: { x: 'abcb', escape: '\\' } },
        { word: '"${x/$pattern/A}:${x/"$pattern"/A}"', environment: { x: 'abcb', pattern: '#a' } },
        { shell: 'zsh', word: '"${x/#%a*/whole}:${x/#%a/partial}:${x/#a/prefix}:${x/%b/suffix}"', environment: { x: 'abcb' } },
        { word: String.raw`a"b c"'d'\ e` },
        { word: String.raw`"a\$b\\c\d\"e"` },
        { word: String.raw`$'\u00410'` },
        { shell: '/bin/bash', word: String.raw`$'\u00410'` },
        ...Record.values(InstalledShell.charsets).flatMap(
            (environment) =>
                [
                    { word: String.raw`$'\x4g\101\cA\e\q\U0001F600'`, environment },
                    { shell: 'zsh', word: String.raw`$'\x4g\101\C-a\e\q\U0001F600'`, environment, unsupported: { feature: 'nonAsciiUnicode', shape: { failed: 'Bytes' } } },
                ] as const,
        ),
        { word: String.raw`$'a\0b'c` },
        { word: String.raw`$'\xff'`, shape: [anyUnknown] },
        { word: '$x', environment: { x: 'a:b c' }, startup: 'IFS=:' },
        { word: '/tmp/$x', startup: 'x=changed', shape: [{ prefix: '/tmp/', suffix: '' }, anyUnknown], exact: false },
        { shell: 'zsh', word: '"/tmp/$x/y"', startup: 'x=changed', shape: [{ prefix: '/tmp/', suffix: '/y' }] },
        { word: '$nope' },
        { word: '"$nope"' },
        { word: '"$x:${#x}"', startup: 'set -u', environment: { x: '' } },
        ...(
            [
                { expressions: ['"$nope"', '"${#nope}"'], startup: 'set -u', shape: { failed: 'Variable', variable: 'nope' } },
                { expressions: ['$((2**-1))', '$((08))'], shape: { failed: 'Arithmetic' } },
            ] as const
        ).flatMap(({ expressions, ...options }) => expressions.map((word) => ({ word, ...options }))),
        { word: '"${X:-/safe}/y:${X-/safe}/y"', environment: { X: '' } },
        { word: '${5:-a b}' },
        { word: `"\${u:-'a'}"\${u-"b c"}` },
        { word: '"${x:=${y:=one two}}:$x:$y:${x:=${missing:?}}:${x:-$(printf skipped)}"', environment: { x: '' } },
        { word: '"${!ref:=new}:$ref:$target:${!ref}"', environment: { ref: 'target' } },
        { word: '"${a[2]:=last}:${a[0]:=first}:${a[0]:=ignored}:${a[1]-none}:${a[-1]}:${a[-2]-hole}:${#a[@]}:${a[*]:1}"' },
        { word: '"${x:=$((++i))}:${x:=$((++i))}:${x:+$((++i))}:$i"' },
        { word: '${1:=v}', shape: { failed: 'Variable', variable: '1' } },
        { shell: 'zsh', word: '"${1:=v}"', shape: [anyUnknown] },
        { word: '${x:+set}', environment: { x: '' } },
        { word: '${x?m}${u:?}', environment: { x: 'v' }, shape: { failed: 'Variable', variable: 'u' } },
        { shell: 'zsh', word: '${x:?}', environment: { x: '' }, shape: { failed: 'Variable', variable: 'x' } },
        { word: '${#x}.${x:t}', environment: { x: 'abc' } },
        { word: '${x#*/}.${x##*/}.${x%/*}.${x%%/*}', environment: { x: 'a/b/c' } },
        { word: '${x/b/B}.${x//b/B}.${x/#a/A}.${x/%b/B}.${x/b*/Z}.${x//[bc]/Z}.${x/b/<&>}', environment: { x: 'abcb' } },
        { shell: '/bin/bash', word: '${x/b/<&>}', environment: { x: 'abcb' } },
        { word: '${x^^}${x,}${x^}', environment: { x: 'aBc' } },
        { shell: '/bin/bash', word: '${x^^}', environment: { x: 'aBc' }, unsupported: { feature: 'caseModification', shape: { failed: 'Unsupported' } } },
        { word: '${x:1:-1}${x: -2}', environment: { x: 'abcd' } },
        { shell: '/bin/bash', word: '${x:1:-1}', environment: { x: 'abcd' }, unsupported: { feature: 'negativeLength', shape: { failed: 'Arithmetic' } } },
        { word: '"${x:5:-1}"', environment: { x: 'abc' } },
        { shell: 'zsh', word: '"${x:5:-1}"', environment: { x: 'abc' }, shape: [anyUnknown] },
        { word: '${x/#/p}.${x/%/s}', environment: { x: 'abc' } },
        { shell: 'zsh', word: '${x:h:r}.${x:e}.${x:u}', environment: { x: '/a/b.c' } },
        { shell: 'zsh', word: '$x:t:r.$x:/bin', environment: { x: '/a/b.c' } },
        { shell: 'zsh', word: '${x:h}.${y:a}', environment: { x: 'b.c', y: '../a/./b' } },
        { shell: 'zsh', word: '${${x#a/}%.c}.${${x:t}:r}', environment: { x: 'a/b.c' } },
        { shell: 'zsh', word: '"${x[@]}.${#x[@]}.${x[2]}"${#u[@]}', environment: { x: 'a b' } },
        { shell: 'zsh', word: '${(U)x}${+x}${+nope}', environment: { x: 'aBc' } },
        { shell: 'zsh', word: '${(j.,.)@}', operands: ['a', '', 'b c'] },
        ...['${(s.:.)x}', '"${(s.:.)x}"', '"${(@s.:.)x}"'].map((word) => ({ shell: 'zsh', word, environment: { x: 'a::b:' } })),
        { shell: 'zsh', word: '${(f)x}', environment: { x: 'l1\nl2' } },
        { word: '"$@"' },
        { shell: '/bin/bash', word: '"${*}"${y##*/}', environment: { y: ' ' } },
        { shell: '/bin/sh', word: '""${y}""', environment: { y: ' ' } },
        { word: '""${y}""', environment: { y: ' ' } },
        { shell: '/bin/sh', word: 'a${y}"${x}"', environment: { x: '', y: ' ' } },
        { shell: 'dash', word: '"$@"${y}', environment: { y: '' }, operands: ['a', ''] },
        { shell: 'dash', word: '"$@"${y}', environment: { y: '  ' }, operands: ['a'] },
        { word: '$@', startup: 'IFS=:', operands: ['a', ':b'] },
        { word: '${@:-x}' },
        { word: '"${@:-x}"', operands: ['', ''] },
        { shell: 'zsh', word: '"${*:-x}"', operands: [''] },
        { word: '$#.$0.$?', operands: ['a', 'b'] },
        { word: '"${@:2}"', operands: ['a', 'b', 'c'] },
        { shell: 'zsh', word: '${@:0:1}.${@[1]}', operands: ['a b', 'c'] },
        { shell: 'zsh', word: '${@[0]}.${@[1]}', operands: ['a', 'b'], startup: 'setopt ksharrays' },
        { word: '~/x', environment: { HOME: '/h' } },
        { shell: 'zsh', word: "~+'*'", shape: [{ prefix: '', suffix: '*' }] },
        { word: "~+'*'" },
        { word: '~-' },
        { shell: 'zsh', word: '~-', shape: [anyUnknown] },
        { word: '~root', shape: [anyUnknown] },
        { shell: 'zsh', word: '~nosuch/x', shape: [{ prefix: '', suffix: '/x' }] },
        { word: '~"/x"', environment: { HOME: '/h' } },
        { word: 'a=~/x:~/y', environment: { HOME: '/h' } },
        { shell: '/bin/sh', word: 'a=~/x', environment: { HOME: '/h' } },
        { shell: 'dash', word: '{a,b}' },
        { shell: 'zsh', word: '{a,b}${@}', operands: ['', ' '], shape: [anyUnknown], exact: false },
        { word: 'x{Z..a}' },
        { shell: 'zsh', word: '{Z..a}' },
        ...['bash', '/bin/bash'].map((shell) => ({ shell, word: '{01..03}' })),
        { shell: '/bin/bash', word: '{1..5..2}' },
        { shell: 'zsh', word: '{1..3..0}', shape: [anyUnknown], exact: false },
        { word: '{1..3..-1}' },
        { word: 'x{1,2}{a,b}{a}' },
        { word: '$((y=4))$y.$((x+1)).$((2**62*4)).$((16#ff)).$((64#@)).$((010))', environment: { x: '2' } },
        { word: '$((1<<64)).$((1<<-1)).$((-8>>1)).$((5|3)).$((5^3)).$((~5)).$((7/-2)).$((-7%3))' },
        { shell: 'zsh', word: '$((x=1,x&&=0,x)).$((010)).$((0b101))' },
        { shell: 'dash', word: '${x#a}$((1<<2))$y', environment: { x: 'ab', y: 'c d' } },
        { word: '$((x))', environment: { x: '1+2' }, shape: [anyUnknown], exact: false },
        { word: '$((x))', environment: { x: 'y', y: 'x' }, shape: { failed: 'Arithmetic' } },
        { word: '"$((0 && (1 / 0))):$((1 || (1 / 0)))"' },
        { word: `"$(printf 'a b')"`, shape: [anyUnknown] },
        { word: `$(printf 'a b')`, shape: [anyUnknown], exact: false },
        { word: '<(:)', shape: [anyUnknown] },
        { shell: '/bin/bash', word: 'x"$(printf %s "{a,b}")"', shape: [{ prefix: 'x', suffix: '' }], unsupported: { feature: 'commandQuotes', shape: [anyUnknown], exact: false } },
        { shell: '/bin/bash', word: `"$(printf %s '{a,b}' {c,d})"`, shape: [anyUnknown] },
        { shell: '/bin/bash', word: 'x"${u:+"{a,b}"y"{c,d}"}"', environment: { u: 'v' } },
        { word: '"${u#"{a,v}"}"${u/v/"{c,d}"}', environment: { u: 'va' } },
        { word: '"${u:-${w:-"{a,b}"}}"', environment: { u: 'v' } },
        { word: `"\${u:+"'{a,b}'"}"`, environment: { u: 'v' }, unsupported: { feature: 'parameterQuotes', shape: [anyUnknown], exact: false } },
        ...['=nosuch', '${u:-=rec}', '""=rec'].map((word) => ({ shell: 'zsh', word, shape: [anyUnknown] })),
        { shell: 'zsh', word: '=rec', startup: 'setopt noequals' },
        { shell: 'zsh', word: '$@=rec', operands: ['a', ''], shape: [undefined, anyUnknown] },
        { shell: 'zsh', word: '$x"="rec', environment: { x: '' } },
        { shell: 'zsh', word: '${x/a/b}=rec', environment: { x: '' }, shape: [anyUnknown] },
        { shell: 'zsh', word: '$y=rec', environment: { y: 'a ' }, startup: 'setopt shwordsplit', shape: [undefined, anyUnknown] },
        { shell: 'zsh', word: '$x', environment: { x: 'a' }, startup: 'setopt ksharrays' },
        { word: String.raw`"*".txt\*` },
        { word: '$g', environment: { g: '*.txt' }, shape: [{ paths: 'Kept' }], exact: false },
        { shell: 'zsh', word: '$g', environment: { g: '*.txt' } },
        { shell: 'zsh', word: '${~g}', environment: { g: '*.txt' }, shape: [{ paths: 'Failed' }], exact: false },
        { word: '.*', startup: 'shopt -u globskipdots', shape: [{ paths: 'Kept' }], exact: false },
        { shell: '/bin/bash', word: '.*', shape: [{ paths: 'Kept' }], exact: false },
        { word: '*.txt', startup: 'set -f' },
        { shell: 'zsh', word: '*(.)', shape: [{ paths: 'Failed' }], exact: false },
        { word: '@(a|b).txt', startup: 'shopt -s extglob', shape: [anyUnknown, { prefix: '', suffix: '.txt' }], exact: false },
    ])(
        'predicts field boundaries and failures for $word in $shell with $startup',
        Effect.fnUntraced(function* ({ shell = 'bash', word, shape, exact = true, unsupported, ...options }) {
            const { workspace } = yield* InstalledShell;
            const observed = yield* expandBesideRun(shell, word, { ...options, cwd: workspace });
            const { expansion, dialect } = observed;
            const expected = unsupported === undefined || dialect.supports(unsupported.feature) ? { shape, exact } : { exact, ...unsupported };
            assert.deepStrictEqual([shapeOf(expansion), expansion.exact], [expected.shape ?? observed.records[0]?.args.length, expected.exact], Formatter.format({ fields: expansion.fields, errors: expansion.errors }));
            assertArguments(observed);
        }),
    );

    it.effect.each([...['${outer:=${missing:?${inner:=2}}}', '${outer:?${missing:?}}', '$((0 && ${missing:?}))'].map((word) => ({ word, shape: { failed: 'Variable', variable: 'missing' } })), { word: '$((inner=2,1/0,outer=3))', shape: { failed: 'Arithmetic' } }])(
        'preserves only assignments reached before $word stops expansion in Bash',
        Effect.fnUntraced(function* ({ word, shape }) {
            const before = `trap 'rec "\${early-unset}" "\${inner-unset}" "\${outer-unset}" "\${late-unset}"' EXIT\nrec `;
            const { expansion, records, exit } = yield* expandBesideRun('bash', `"\${early:=1}${word}\${late:=9}"`, { before });
            const bindings = ['early', 'inner', 'outer', 'late'].map((name) => Option.getOrThrow(expansion.scope.get(name).items)[0] ?? 'unset');
            assert.deepStrictEqual([shapeOf(expansion), expansion.fields, expansion.errors.length, exit !== 0], [shape, [], 1, true]);
            assert.deepStrictEqual([bindings], records.map(Struct.get('args')));
        }),
    );

    it.effect.each([
        ...['', 'shopt -s dotglob'].map((startup) => ({ shell: 'bash', word: '*.txt', startup })),
        ...['', 'shopt -s globstar'].map((startup) => ({ shell: 'bash', word: '**/*.txt', startup })),
        { shell: 'zsh', word: '**/*.txt', startup: '' },
        ...['', 'shopt -s nullglob', 'shopt -s nullglob failglob'].map((startup) => ({ shell: 'bash', word: '*.zz', startup })),
        ...['', 'setopt nonomatch', 'setopt nullglob'].map((startup) => ({ shell: 'zsh', word: '*.zz', startup })),
    ])(
        '$shell applies $startup to pathname matches for $word',
        Effect.fnUntraced(function* ({ shell, word, startup }) {
            const [fs, { workspace }] = yield* Effect.all([FileSystem.FileSystem, InstalledShell]);
            const files = yield* fs.readDirectory(workspace, { recursive: true });
            const { expansion, exit, records } = yield* expandBesideRun(shell, word, { startup, environment: InstalledShell.charsets.ascii, cwd: workspace });
            const field = Option.getOrThrow(Array.head(expansion.fields));
            const unmatched = Option.getOrThrow(field.unmatched);
            const matched = files.filter((file) => Option.getOrThrow(field.matches(file)));
            const isUnmatched = matched.length === 0;
            const argumentsByPolicy = { Kept: [[word]], Dropped: [[]], Failed: [] };
            assert.deepStrictEqual([expansion.exact, expansion.fields.length, exit === 0, records.map(Struct.get('args'))], [false, 1, !isUnmatched || unmatched !== 'Failed', isUnmatched ? argumentsByPolicy[unmatched] : [matched.toSorted()]]);
        }),
    );

    // --- [WORD_ROLES]

    it.effect.each<{ readonly shell: string; readonly role: keyof typeof positions; readonly word: string; readonly shape?: ReturnType<typeof shapeOf> } & Parameters<typeof expandBesideRun>[2]>([
        { shell: 'bash', role: 'Assignment', word: '$y', environment: { y: 'a  b *' } },
        { shell: 'bash', role: 'Assignment', word: '{a,b}' },
        { shell: 'bash', role: 'Assignment', word: '~/a:~/b', environment: { HOME: '/h' } },
        { shell: 'bash', role: 'Assignment', word: '$@', environment: { IFS: ':' }, operands: ['p', 'q'] },
        { shell: 'zsh', role: 'Assignment', word: '$@', environment: { IFS: ':' }, operands: ['p', 'q'] },
        { shell: 'bash', role: 'Heredoc', word: String.raw`"a" \"$y\" \$y ~/z * \q $@`, environment: { y: 'v w' }, operands: ['p', 'q'] },
        { shell: 'bash', role: 'VerbatimHeredoc', word: '$y', environment: { y: 'ink' } },
        { shell: 'bash', role: 'Operand', word: '$y', environment: { y: 'a  b *' } },
        { shell: 'bash', role: 'Pattern', word: '"a*"*', environment: { subject: 'a*b' }, shape: ['Strings'] },
        { shell: 'bash', role: 'Pattern', word: '"a*"*', environment: { subject: 'axb' }, shape: ['Strings'] },
        { shell: 'bash', role: 'Pattern', word: '$z', environment: { z: 'a*', subject: 'axb' }, shape: ['Strings'] },
        { shell: 'zsh', role: 'Pattern', word: '$z', environment: { z: 'a*', subject: 'axb' } },
        { shell: 'bash', role: 'Redirect', word: '$y', environment: { y: 'a b' }, shape: { failed: 'Ambiguous' } },
        { shell: 'bash', role: 'Redirect', word: '{m,n}', shape: { failed: 'Ambiguous' } },
        { shell: 'zsh', role: 'Redirect', word: '{m,n}' },
        { shell: 'dash', role: 'Redirect', word: '$y', environment: { y: 'a b' } },
        { shell: '/bin/sh', role: 'Redirect', word: '$y', environment: { y: 'a b' } },
    ])(
        '$shell expands $word in $role position matching the real shell',
        Effect.fnUntraced(function* ({ shell, role, word, shape, ...options }) {
            const { before, after, ending } = positions[role];
            const { expansion, exit, records } = yield* expandBesideRun(shell, word, { ...options, before, after });
            const fields = expansion.fields.map((field) => (role === 'Pattern' ? `${Option.getOrThrow(field.matches(options.environment?.['subject'] ?? ''))}` : Option.getOrThrow(field.text)));
            const output = ending === undefined ? { args: fields, input: '' } : { args: [], input: `${fields.join('')}${ending}` };
            const success = Option.isNone(expansion.failed);
            const count = ending === undefined ? records[0]?.args.length : 1;
            assert.deepStrictEqual([shapeOf(expansion), success, success ? [output] : []], [shape ?? count, exit === 0, records.map(Struct.pick(['args', 'input']))]);
        }),
    );

    it.effect(
        'hides redacted expressions from field text and formatting while the real shell receives them',
        Effect.fnUntraced(function* () {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const script = yield* shell.script(standard.bash)`rec ${Redacted.make('hunter2')} "a${Redacted.make('b c')}"`;
            const expansions = script.tree
                .nodes('Word')
                .slice(1)
                .map((word) => script.expand(word));
            const { records } = yield* installedShell.run(script.argv());
            assert.deepStrictEqual(expansions.map(shapeOf), [[anyUnknown], [anyUnknown]]);
            assert.notMatch(Formatter.format(expansions), /b c|hunter2/v);
            assert.deepStrictEqual(records.map(Struct.get('args')), [['hunter2', 'ab c']]);
        }),
    );

    it.effect.each([
        { shell: 'bash', logical: true },
        { shell: 'zsh', logical: false },
    ])(
        '$shell expands ~+ to the PWD it inherits when logical=$logical, else to the physical directory',
        Effect.fnUntraced(function* ({ shell, logical }) {
            const [installedShell, fs, path] = yield* Effect.all([InstalledShell, FileSystem.FileSystem, Path.Path]);
            const linked = path.join(yield* fs.makeTempDirectoryScoped(), 'linked');
            yield* fs.symlink(installedShell.workspace, linked);
            const directory = logical ? linked : yield* fs.realPath(linked);
            const { expansion, records } = yield* expandBesideRun(shell, '~+', { environment: { PWD: logical ? linked : '/' }, cwd: linked });
            assert.deepStrictEqual([expansion.fields.map(Struct.get('text')), records.map(Struct.get('args'))], [[Option.some(directory)], [[directory]]]);
        }),
    );

    // --- [GENERATED_WORDS]

    it.effect.prop(
        'expands any composite word as the real shell does',
        { shell: Schema.Literals(['bash', 'zsh', '/bin/bash']), word: words, x: values, y: values, operands: Arbitrary.array(values, { maxLength: 3 }) },
        Effect.fnUntraced(function* ({ shell, word, x, y, operands }) {
            const { workspace } = yield* InstalledShell;
            assertArguments(yield* expandBesideRun(shell, word, { environment: { x, y, HOME: '/home/u' }, operands, cwd: workspace }));
        }, Effect.scoped),
        { arbitrary: { runs: 60, seed: 2026 } },
    );

    it.effect.prop(
        'splits adjacent expansions between literal edges using mixed IFS',
        { x: values, y: values },
        Effect.fnUntraced(function* ({ x, y }) {
            yield* Effect.forEach(
                mixedSeparators,
                Effect.fnUntraced(function* ({ shell, startup }) {
                    const { expansion, exit, records } = yield* expandBesideRun(shell, 'L${1}${2}R', { startup, operands: [x, y] });
                    assert.deepStrictEqual([exit, expansion.failed, expansion.exact, [expansion.fields.map(({ text }) => Option.getOrThrow(text))]], [0, Option.none(), true, records.map(Struct.get('args'))], shell);
                }),
                { concurrency: 'unbounded', discard: true },
            );
        }, Effect.scoped),
        { arbitrary: { runs: 30, seed: 2026 } },
    );

    // --- [PATHS]

    it.effect.prop(
        'resolves any path, and the directories before any glob, as POSIX resolves them',
        { directory: Arbitrary.array(segment, { maxLength: 4 }), leading: Schema.Literals(['', '/', '//']), target: Arbitrary.array(segment, { minLength: 1, maxLength: 5 }), trailing: Schema.Literals(['', '/']) },
        Effect.fnUntraced(function* ({ directory, leading, target, trailing }) {
            const base = `/${directory.join('/')}`;
            const path = `${leading}${target.join('/')}${trailing}`;
            const escapedPath = path.replaceAll(/[ \[\]]/gv, String.raw`\$&`);
            const cwd = Field.known(base);
            const [plain, glob] = yield* Effect.all([fieldOf(escapedPath), fieldOf(`${escapedPath}/*.png`)]);
            const resolved = posix.resolve(base, path);
            const pages = glob.resolve(cwd);
            assert.deepStrictEqual([plain.resolve(cwd).text, pages.prefix, pages.matches(posix.join(resolved, 'x.png')), pages.matches(posix.join(resolved, 'deeper', 'x.png'))], [Option.some(resolved), posix.join(resolved, '/'), Option.some(true), Option.some(false)]);
        }),
        { arbitrary: { runs: 100, seed: 2026 } },
    );

    it.effect.each([
        { word: "''", prefix: '', suffix: '', text: Option.some('') },
        { word: '"../ink/$$.png"', prefix: '/work/ink/', suffix: '.png', text: Option.none() },
        { word: '"..$$.png"', prefix: '/work/art/..', suffix: '.png', text: Option.none() },
        { word: '"$$.png"', prefix: '', suffix: '.png', text: Option.none() },
        { word: '*/../x', prefix: '/work/art/', suffix: '/../x', text: Option.none() },
    ])(
        'resolves $word against /work/art only as far as its known directories reach',
        Effect.fnUntraced(function* ({ word, prefix, suffix, text }) {
            const field = yield* fieldOf(word);
            const resolved = field.resolve(workingDirectory);
            assert.deepStrictEqual([resolved.prefix, resolved.suffix, resolved.text], [prefix, suffix, text]);
            assert.deepStrictEqual(
                resolved.pieces.filter(({ _tag }) => _tag === 'Unknown'),
                field.pieces.filter(({ _tag }) => _tag === 'Unknown'),
            );
        }),
    );

    it.effect.each([
        { word: 'ink', count: 1, prefix: 'nk', suffix: 'nk', text: Option.some('nk') },
        { word: 'ink', count: 5, prefix: '', suffix: '', text: Option.some('') },
        { word: `'--'output="pre$$.png"`, count: 9, prefix: 'pre', suffix: '.png', text: Option.none() },
        { word: '"-o$$.png"', count: 5, prefix: '', suffix: '.png', text: Option.none() },
    ])(
        'drops $count characters of $word, never past unknown text',
        Effect.fnUntraced(function* ({ word, count, prefix, suffix, text }) {
            const rest = (yield* fieldOf(word)).drop(count);
            assert.deepStrictEqual([rest.prefix, rest.suffix, rest.text], [prefix, suffix, text]);
        }),
    );

    it.effect.each([
        { word: '/', root: '/', included: ['/etc/passwd', '/.hidden'], excluded: ['relative/file'] },
        { word: "'a[1]'", root: '/work/art/a[1]', included: ['/work/art/a[1]/file'], excluded: ['/work/art/a1/file'] },
        { word: '/work/ink/', root: '/work/ink', included: ['/work/ink/red/page.png'], excluded: ['/work/inkwell/page.png'] },
        { word: '..', root: '/work', included: ['/work/page.png'], excluded: ['/workshop/page.png'] },
    ])(
        'resolves $word against /work/art before or after selecting descendants of $root',
        Effect.fnUntraced(function* ({ word, root, included, excluded }) {
            const path = yield* fieldOf(word);
            const trees = [path.resolve(workingDirectory).subtree, Option.map(path.subtree, (tree) => tree.resolve(workingDirectory))].map(
                Option.map((tree) => ({ root: tree.treeRoot, included: included.filter((candidate) => Option.contains(tree.matches(candidate), true)), excluded: excluded.filter((candidate) => Option.contains(tree.matches(candidate), false)) })),
            );
            assert.deepStrictEqual(trees, Array.replicate(Option.some({ root: Option.some(root), included, excluded }), 2));
        }),
    );

    it.effect.each([
        { word: 'a/**', startup: 'shopt -s globstar dotglob', root: Option.some('/work/art/a') },
        { word: 'a/**', startup: 'shopt -s globstar', root: Option.none() },
        { word: 'a/**', startup: 'shopt -s dotglob', root: Option.none() },
        { word: "'a/**'", startup: 'shopt -s globstar dotglob', root: Option.none() },
    ])(
        'reads $word under $startup as a tree only where it reaches every descendant',
        Effect.fnUntraced(function* ({ word, startup, root }) {
            const field = yield* fieldOf(word, startup);
            assert.deepStrictEqual(field.resolve(workingDirectory).treeRoot, root);
        }),
    );

    it.effect(
        'spans no tree under an empty path',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual((yield* fieldOf("''")).subtree, Option.none());
        }),
    );
});
