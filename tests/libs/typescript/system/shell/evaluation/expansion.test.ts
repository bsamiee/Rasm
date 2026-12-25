import { posix } from 'node:path';
import { assert, layer } from '@effect/vitest';
import type { Expansion } from '@rasm/shell/evaluation/expansion';
import { Shell } from '@rasm/shell/shell';
import type { Script } from '@rasm/shell/syntax/script';
import { Arbitrary, Array, Effect, FileSystem, Formatter, Option, Path, Record, Redacted, Schema, Struct } from 'effect';
import { InstalledDialects } from '#/installed-dialects';
import { InstalledShell } from '#/installed-shell';

// --- [OPERATIONS] ----------------------------------------------------------------------

const shapeOf = ({ failed, fields }: Expansion) => {
    const shapes = fields.map(({ text, matching, prefix, suffix }) => (Option.isSome(text) ? undefined : Option.match(matching, { onNone: () => ({ prefix, suffix }), onSome: (matcher) => (matcher._tag === 'Paths' ? { paths: matcher.unmatched } : matcher._tag) })));
    return Option.match(failed, { onNone: () => (shapes.every((shape) => shape === undefined) ? fields.length : shapes), onSome: ({ _tag }) => ({ failed: _tag }) });
};

const expandAt = (script: Script, start: number) => script.expand(Option.getOrThrow(Array.findLast(script.tree.nodes('Word'), (word) => word.start === start)));

// --- [FIXTURES] ------------------------------------------------------------------------

const anyUnknown = { prefix: '', suffix: '' };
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
                    `"\${x}"`,
                    `"\${1}"`,
                    `"\${@}"`,
                    `"\${*}"`,
                    `"a\${x}b"`,
                    `\${x}`,
                    `\${y}`,
                    `\${u}`,
                    `\${1}`,
                    `\${@}`,
                    `\${*}`,
                    `\${#}`,
                    `\${#x}`,
                    `\${x:-d e}`,
                    `\${u-d}`,
                    `\${x:+p}`,
                    `\${x#a}`,
                    `\${y##*/}`,
                    `\${x/a/b}`,
                    `\${u:?}`,
                    '{a,b}',
                    '{1..3}',
                    '{,c}',
                    '*',
                    '?',
                    '[ab]',
                    '$((1+2))',
                    '$((1/0))',
                    `$((\${#x}*2))`,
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
const segment = Arbitrary.schema(Schema.Literals(['a', 'b', 'dir', '.', '..', 'a[1]', 'space name']));

const expandBesideRun = Effect.fnUntraced(function* (
    program: string,
    [before, word, after]: readonly [string, string, string],
    { startup, environment, operands = [], cwd }: { readonly startup?: string | undefined; readonly environment?: Readonly<Record<string, string>> | undefined; readonly operands?: readonly string[] | undefined; readonly cwd?: string },
) {
    const [shell, installedShell, { start }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
    const started = yield* start(program, { startup, environment });
    const script = yield* shell.parse(`${before}${word}${after}`, { dialect: started.dialect, operands, ...(cwd !== undefined && { cwd }) });
    const { exit, records } = yield* installedShell.run(script.argv(...operands), started.environment, cwd);
    const expansion = expandAt(script, before.length);
    return {
        dialect: started.dialect,
        exit,
        records,
        expansion,
        fits: Option.isSome(expansion.failed)
            ? exit !== 0 && Array.isReadonlyArrayEmpty(records)
            : Array.match(records, {
                  onEmpty: () => exit !== 0 && Array.isReadonlyArrayNonEmpty(expansion.errors),
                  onNonEmpty: ([{ args }, ...later]) =>
                      exit === 0 &&
                      Array.isReadonlyArrayEmpty(later) &&
                      installedShell.fits(
                          expansion.fields.map((field) => ({ field, exact: expansion.exact || Option.isSome(field.text) })),
                          args,
                      ),
              }),
    };
});

const fieldOf = Effect.fnUntraced(function* (word: string, startup?: string) {
    const [shell, { start }] = yield* Effect.all([Shell, InstalledDialects]);
    const { dialect } = yield* start('bash', { startup });
    const expansion = expandAt(yield* shell.parse(`rec ${word}`, { dialect }), 4);
    return Option.getOrThrow(Array.head(expansion.fields));
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(InstalledDialects.layer, { excludeTestServices: true })('expansion', (it) => {
    it.effect.each<{ readonly shell: string; readonly word: string; readonly shape: unknown; readonly exact: boolean; readonly unsupported?: { readonly feature: Parameters<Script['dialect']['supports']>[0]; readonly shape: unknown; readonly exact?: boolean } } & Parameters<typeof expandBesideRun>[2]>([
        { shell: 'bash', word: String.raw`a"b c"'d'\ e`, shape: 1, exact: true },
        { shell: 'bash', word: String.raw`"a\$b\\c\d\"e"`, shape: 1, exact: true },
        { shell: 'bash', word: String.raw`$'\u00410'`, shape: 1, exact: true },
        { shell: '/bin/bash', word: String.raw`$'\u00410'`, shape: 1, exact: true },
        ...Record.values(InstalledShell.charsets).flatMap((environment) => [
            { shell: 'bash', word: String.raw`$'\x4g\101\cA\e\q\U0001F600'`, environment, shape: 1, exact: true },
            { shell: 'zsh', word: String.raw`$'\x4g\101\C-a\e\q\U0001F600'`, environment, shape: 1, unsupported: { feature: 'nonAsciiUnicode' as const, shape: { failed: 'Bytes' } }, exact: true },
        ]),
        { shell: 'bash', word: String.raw`$'a\0b'c`, shape: 1, exact: true },
        { shell: 'bash', word: String.raw`$'\xff'`, shape: [anyUnknown], exact: true },
        { shell: 'bash', word: '$x', environment: { x: 'a b' }, shape: 2, exact: true },
        { shell: 'zsh', word: '$x', environment: { x: 'a b' }, shape: 1, exact: true },
        { shell: 'bash', word: '$x', environment: { x: 'a:b c' }, startup: 'IFS=:', shape: 2, exact: true },
        { shell: 'bash', word: '$x', environment: { x: 'a :b::c' }, startup: "IFS=' :'", shape: 4, exact: true },
        { shell: 'bash', word: '/tmp/$x', startup: 'x=changed', shape: [{ prefix: '/tmp/', suffix: '' }, anyUnknown], exact: false },
        { shell: 'zsh', word: '"/tmp/$x/y"', startup: 'x=changed', shape: [{ prefix: '/tmp/', suffix: '/y' }], exact: true },
        { shell: 'bash', word: '$nope', shape: 0, exact: true },
        { shell: 'bash', word: '"$nope"', shape: 1, exact: true },
        { shell: 'bash', word: '"$nope"', startup: 'set -u', shape: { failed: 'Variable' }, exact: true },
        { shell: 'bash', word: '"$x"', startup: 'set -u', environment: { x: '' }, shape: 1, exact: true },
        { shell: 'bash', word: `\${X:-/safe}/y`, environment: { X: '' }, shape: 1, exact: true },
        { shell: 'bash', word: `\${X-/safe}/y`, environment: { X: '' }, shape: 1, exact: true },
        { shell: 'bash', word: `\${5:-a b}`, shape: 2, exact: true },
        { shell: 'bash', word: `"\${u:-'a'}"\${u-"b c"}`, shape: 1, exact: true },
        { shell: 'bash', word: `\${x:=v}$x`, environment: { x: '' }, shape: 1, exact: true },
        { shell: 'bash', word: `\${1:=v}`, shape: { failed: 'Variable' }, exact: true },
        { shell: 'zsh', word: `"\${1:=v}"`, shape: [anyUnknown], exact: true },
        { shell: 'bash', word: `\${x:+set}`, environment: { x: '' }, shape: 0, exact: true },
        { shell: 'bash', word: `\${x?m}\${u:?}`, environment: { x: 'v' }, shape: { failed: 'Variable' }, exact: true },
        { shell: 'zsh', word: `\${x:?}`, environment: { x: '' }, shape: { failed: 'Variable' }, exact: true },
        { shell: 'bash', word: `\${#x}.\${x:t}`, environment: { x: 'abc' }, shape: 1, exact: true },
        { shell: 'bash', word: `\${x#*/}.\${x##*/}.\${x%/*}.\${x%%/*}`, environment: { x: 'a/b/c' }, shape: 1, exact: true },
        { shell: 'bash', word: `\${x/b/B}.\${x//b/B}.\${x/#a/A}.\${x/%b/B}.\${x/b*/Z}.\${x//[bc]/Z}.\${x/b/<&>}`, environment: { x: 'abcb' }, shape: 1, exact: true },
        { shell: '/bin/bash', word: `\${x/b/<&>}`, environment: { x: 'abcb' }, shape: 1, exact: true },
        { shell: 'bash', word: `\${x^^}\${x,}\${x^}`, environment: { x: 'aBc' }, shape: 1, exact: true },
        { shell: '/bin/bash', word: `\${x^^}`, environment: { x: 'aBc' }, shape: 1, unsupported: { feature: 'caseModification', shape: { failed: 'Unsupported' } }, exact: true },
        { shell: 'bash', word: `\${x:1:-1}\${x: -2}`, environment: { x: 'abcd' }, shape: 1, exact: true },
        { shell: '/bin/bash', word: `\${x:1:-1}`, environment: { x: 'abcd' }, shape: 1, unsupported: { feature: 'negativeLength', shape: { failed: 'Arithmetic' } }, exact: true },
        { shell: 'bash', word: `"\${x:5:-1}"`, environment: { x: 'abc' }, shape: 1, exact: true },
        { shell: 'zsh', word: `"\${x:5:-1}"`, environment: { x: 'abc' }, shape: [anyUnknown], exact: true },
        { shell: 'bash', word: `\${x/#/p}.\${x/%/s}`, environment: { x: 'abc' }, shape: 1, exact: true },
        { shell: 'zsh', word: `\${x:h:r}.\${x:e}.\${x:u}`, environment: { x: '/a/b.c' }, shape: 1, exact: true },
        { shell: 'zsh', word: '$x:t:r.$x:/bin', environment: { x: '/a/b.c' }, shape: 1, exact: true },
        { shell: 'zsh', word: `\${x:h}.\${y:a}`, environment: { x: 'b.c', y: '../a/./b' }, shape: 1, exact: true },
        { shell: 'zsh', word: `\${\${x#a/}%.c}.\${\${x:t}:r}`, environment: { x: 'a/b.c' }, shape: 1, exact: true },
        { shell: 'zsh', word: `"\${x[@]}.\${#x[@]}.\${x[2]}"\${#u[@]}`, environment: { x: 'a b' }, shape: 1, exact: true },
        { shell: 'zsh', word: `\${(U)x}\${+x}\${+nope}`, environment: { x: 'aBc' }, shape: 1, exact: true },
        { shell: 'zsh', word: `\${(j.,.)@}`, operands: ['a', '', 'b c'], shape: 1, exact: true },
        { shell: 'zsh', word: `\${(s.:.)x}`, environment: { x: 'a::b:' }, shape: 2, exact: true },
        { shell: 'zsh', word: `"\${(s.:.)x}"`, environment: { x: 'a::b:' }, shape: 3, exact: true },
        { shell: 'zsh', word: `"\${(@s.:.)x}"`, environment: { x: 'a::b:' }, shape: 4, exact: true },
        { shell: 'zsh', word: `\${(f)x}`, environment: { x: 'l1\nl2' }, shape: 2, exact: true },
        { shell: 'bash', word: '"$@"', operands: ['a b', '', 'c'], shape: 3, exact: true },
        { shell: 'bash', word: '$@', operands: ['a b', '', 'c'], shape: 3, exact: true },
        { shell: 'zsh', word: '$@', operands: ['a b', '', 'c'], shape: 2, exact: true },
        { shell: 'bash', word: '"$*"', operands: ['a b', '', 'c'], shape: 1, exact: true },
        { shell: 'bash', word: '"x$@y"', operands: ['1', '2'], shape: 2, exact: true },
        { shell: 'bash', word: '"$@"', shape: 0, exact: true },
        { shell: '/bin/bash', word: `"\${*}"\${y##*/}`, environment: { y: ' ' }, shape: 1, unsupported: { feature: 'leadingNulls', shape: 0 }, exact: true },
        { shell: '/bin/sh', word: `""\${y}""`, environment: { y: ' ' }, shape: 2, unsupported: { feature: 'leadingNulls', shape: 1 }, exact: true },
        { shell: 'bash', word: `""\${y}""`, environment: { y: ' ' }, shape: 2, exact: true },
        { shell: '/bin/sh', word: `a\${y}"\${x}"`, environment: { x: '', y: ' ' }, shape: 2, unsupported: { feature: 'expandedNulls', shape: 1 }, exact: true },
        { shell: 'dash', word: `"$@"\${y}`, environment: { y: '' }, operands: ['a', ''], shape: 2, unsupported: { feature: 'listNulls', shape: 1 }, exact: true },
        { shell: 'dash', word: `"$@"\${y}`, environment: { y: '  ' }, operands: ['a'], shape: 1, unsupported: { feature: 'listSpaces', shape: 2 }, exact: true },
        { shell: 'bash', word: '$@', startup: 'IFS=:', operands: ['a', ':b'], shape: 3, unsupported: { feature: 'ifsJoin', shape: 2 }, exact: true },
        { shell: 'bash', word: `\${@:-x}`, shape: 1, exact: true },
        { shell: 'bash', word: `"\${@:-x}"`, operands: [''], shape: 1, exact: true },
        { shell: 'bash', word: `"\${@:-x}"`, operands: ['', ''], shape: 2, exact: true },
        { shell: 'zsh', word: `"\${@:-x}"`, operands: [''], shape: 1, exact: true },
        { shell: 'zsh', word: `"\${*:-x}"`, operands: [''], shape: 1, exact: true },
        { shell: 'bash', word: `"\${@-x}"`, shape: 1, exact: true },
        { shell: 'zsh', word: `"\${@-x}"`, shape: 0, exact: true },
        { shell: 'bash', word: '$#.$0.$?', operands: ['a', 'b'], shape: 1, exact: true },
        { shell: 'bash', word: `"\${@:2}"`, operands: ['a', 'b', 'c'], shape: 2, exact: true },
        { shell: 'zsh', word: `\${@:0:1}.\${@[1]}`, operands: ['a b', 'c'], shape: 1, exact: true },
        { shell: 'zsh', word: `\${@[0]}.\${@[1]}`, operands: ['a', 'b'], startup: 'setopt ksharrays', shape: 1, exact: true },
        { shell: 'bash', word: '~/x', environment: { HOME: '/h' }, shape: 1, exact: true },
        { shell: 'zsh', word: "~+'*'", shape: [{ prefix: '', suffix: '*' }], exact: true },
        { shell: 'bash', word: "~+'*'", shape: 1, exact: true },
        { shell: 'bash', word: '~-', shape: 1, exact: true },
        { shell: 'zsh', word: '~-', shape: [anyUnknown], exact: true },
        { shell: 'bash', word: '~root', shape: [anyUnknown], exact: true },
        { shell: 'zsh', word: '~nosuch/x', shape: [{ prefix: '', suffix: '/x' }], exact: true },
        { shell: 'bash', word: '~"/x"', environment: { HOME: '/h' }, shape: 1, exact: true },
        { shell: 'bash', word: 'a=~/x:~/y', environment: { HOME: '/h' }, shape: 1, exact: true },
        { shell: '/bin/sh', word: 'a=~/x', environment: { HOME: '/h' }, shape: 1, exact: true },
        { shell: 'bash', word: '{,c}', shape: 1, exact: true },
        { shell: 'zsh', word: '{,c}', shape: 2, exact: true },
        { shell: 'dash', word: '{a,b}', shape: 1, exact: true },
        { shell: 'zsh', word: `{a,b}\${@}`, operands: ['', ' '], shape: [anyUnknown], exact: false },
        { shell: 'bash', word: 'x{Z..a}', shape: 8, exact: true },
        { shell: 'zsh', word: '{Z..a}', shape: 8, exact: true },
        { shell: 'bash', word: '{01..03}', shape: 3, exact: true },
        { shell: '/bin/bash', word: '{01..03}', shape: 3, exact: true },
        { shell: 'bash', word: '{a..e..2}', shape: 3, exact: true },
        { shell: '/bin/bash', word: '{1..5..2}', shape: 3, unsupported: { feature: 'sequenceIncrement', shape: 1 }, exact: true },
        { shell: 'zsh', word: '{a..e..2}', shape: 1, exact: true },
        { shell: 'zsh', word: '{1..3..0}', shape: [anyUnknown], exact: false },
        { shell: 'bash', word: '{1..3..-1}', shape: 3, exact: true },
        { shell: 'bash', word: 'x{1,2}{a,b}{a}', shape: 4, exact: true },
        { shell: 'bash', word: '$((y=4))$y.$((x+1)).$((2**62*4)).$((16#ff)).$((64#@)).$((010))', environment: { x: '2' }, shape: 1, exact: true },
        { shell: 'bash', word: '$((1<<64)).$((1<<-1)).$((-8>>1)).$((5|3)).$((5^3)).$((~5)).$((7/-2)).$((-7%3))', shape: 1, exact: true },
        { shell: 'bash', word: '$((0&&(a=1)))$a.$((1||(a=2)))$a.$((0?(a=3):(a=4)))$a', shape: 1, exact: true },
        { shell: 'zsh', word: '$((x=1,x&&=0,x)).$((010)).$((0b101))', shape: 1, exact: true },
        { shell: 'dash', word: `\${x#a}$((1<<2))$y`, environment: { x: 'ab', y: 'c d' }, shape: 2, exact: true },
        { shell: 'bash', word: '$((x))', environment: { x: '1+2' }, shape: [anyUnknown], exact: false },
        { shell: 'bash', word: '$((x))', environment: { x: 'y', y: 'x' }, shape: { failed: 'Arithmetic' }, exact: true },
        { shell: 'bash', word: '$((1/0))', shape: { failed: 'Arithmetic' }, exact: true },
        { shell: 'bash', word: '$((2**-1))', shape: { failed: 'Arithmetic' }, exact: true },
        { shell: 'bash', word: '$((08))', shape: { failed: 'Arithmetic' }, exact: true },
        { shell: 'bash', word: `"$(printf 'a b')"`, shape: [anyUnknown], exact: true },
        { shell: 'bash', word: `$(printf 'a b')`, shape: [anyUnknown], exact: false },
        { shell: 'bash', word: '<(:)', shape: [anyUnknown], exact: true },
        { shell: '/bin/bash', word: 'x"$(printf %s "{a,b}")"', shape: [{ prefix: 'x', suffix: '' }], unsupported: { feature: 'commandQuotes', shape: [anyUnknown], exact: false }, exact: true },
        { shell: '/bin/bash', word: `"$(printf %s '{a,b}' {c,d})"`, shape: [anyUnknown], exact: true },
        { shell: 'bash', word: `"\${u:-"{a,b}"}"`, shape: 1, unsupported: { feature: 'parameterQuotes', shape: 2 }, exact: true },
        { shell: 'zsh', word: `"\${u:-"{a,b}"}"`, shape: 1, unsupported: { feature: 'parameterQuotes', shape: 2 }, exact: true },
        { shell: '/bin/bash', word: `x"\${u:+"{a,b}"y"{c,d}"}"`, environment: { u: 'v' }, shape: 1, unsupported: { feature: 'parameterQuotes', shape: 4 }, exact: true },
        { shell: 'bash', word: `"\${u#"{a,v}"}"\${u/v/"{c,d}"}`, environment: { u: 'va' }, shape: 1, unsupported: { feature: 'parameterQuotes', shape: 2 }, exact: true },
        { shell: 'bash', word: `"\${u:-\${w:-"{a,b}"}}"`, environment: { u: 'v' }, shape: 1, unsupported: { feature: 'parameterQuotes', shape: 2 }, exact: true },
        { shell: 'bash', word: `"\${u:+"'{a,b}'"}"`, environment: { u: 'v' }, shape: 1, unsupported: { feature: 'parameterQuotes', shape: [anyUnknown], exact: false }, exact: true },
        { shell: 'zsh', word: '=nosuch', shape: [anyUnknown], exact: true },
        { shell: 'zsh', word: '=rec', startup: 'setopt noequals', shape: 1, exact: true },
        { shell: 'zsh', word: `\${u:-=rec}`, shape: [anyUnknown], exact: true },
        { shell: 'zsh', word: '$@=rec', operands: ['a', ''], shape: [undefined, anyUnknown], exact: true },
        { shell: 'zsh', word: '""=rec', shape: [anyUnknown], exact: true },
        { shell: 'zsh', word: '$x"="rec', environment: { x: '' }, shape: 1, exact: true },
        { shell: 'zsh', word: `\${x/a/b}=rec`, environment: { x: '' }, shape: [anyUnknown], exact: true },
        { shell: 'zsh', word: '$y=rec', environment: { y: 'a ' }, startup: 'setopt shwordsplit', shape: [undefined, anyUnknown], exact: true },
        { shell: 'zsh', word: '$x', environment: { x: 'a' }, startup: 'setopt ksharrays', shape: 1, exact: true },
        { shell: 'bash', word: '*.txt', shape: [{ paths: 'Kept' }], exact: false },
        { shell: 'bash', word: '*.zz', startup: 'shopt -s nullglob', shape: [{ paths: 'Dropped' }], exact: false },
        { shell: 'bash', word: '*.zz', startup: 'shopt -s nullglob failglob', shape: [{ paths: 'Failed' }], exact: false },
        { shell: 'zsh', word: '*.zz', shape: [{ paths: 'Failed' }], exact: false },
        { shell: 'zsh', word: '*.zz', startup: 'setopt nonomatch', shape: [{ paths: 'Kept' }], exact: false },
        { shell: 'zsh', word: '*.zz', startup: 'setopt nullglob', shape: [{ paths: 'Dropped' }], exact: false },
        { shell: 'bash', word: String.raw`"*".txt\*`, shape: 1, exact: true },
        { shell: 'bash', word: '$g', environment: { g: '*.txt' }, shape: [{ paths: 'Kept' }], exact: false },
        { shell: 'zsh', word: '$g', environment: { g: '*.txt' }, shape: 1, exact: true },
        { shell: 'zsh', word: `\${~g}`, environment: { g: '*.txt' }, shape: [{ paths: 'Failed' }], exact: false },
        { shell: 'bash', word: '**/*.txt', shape: [{ paths: 'Kept' }], exact: false },
        { shell: 'bash', word: '**/*.txt', startup: 'shopt -s globstar', shape: [{ paths: 'Kept' }], exact: false },
        { shell: 'bash', word: '*.txt', startup: 'shopt -s dotglob', shape: [{ paths: 'Kept' }], exact: false },
        { shell: 'bash', word: '.*', startup: 'shopt -u globskipdots', shape: [{ paths: 'Kept' }], exact: false },
        { shell: '/bin/bash', word: '.*', shape: [{ paths: 'Kept' }], exact: false },
        { shell: 'bash', word: '*.txt', startup: 'set -f', shape: 1, exact: true },
        { shell: 'zsh', word: '*(.)', shape: [{ paths: 'Failed' }], exact: false },
        { shell: 'bash', word: '@(a|b).txt', startup: 'shopt -s extglob', shape: [anyUnknown, { prefix: '', suffix: '.txt' }], exact: false },
    ])(
        '$shell expands $word matching the real shell with exact=$exact',
        Effect.fnUntraced(function* ({ shell, word, shape, exact, unsupported, ...options }) {
            const { workspace } = yield* InstalledShell;
            const { expansion, dialect, exit, records, fits } = yield* expandBesideRun(shell, ['rec ', word, ''], { ...options, cwd: workspace });
            const expected = unsupported === undefined || dialect.supports(unsupported.feature) ? { shape, exact } : { exact, ...unsupported };
            assert.deepStrictEqual([shapeOf(expansion), expansion.exact, fits], [expected.shape, expected.exact, true], Formatter.format({ expansion, features: dialect.features, exit, records }));
        }),
    );

    it.effect.each<{ readonly shell: string; readonly role: 'Assignment' | 'Heredoc' | 'VerbatimHeredoc' | 'Operand' | 'Pattern' | 'Redirect'; readonly word: string; readonly shape: unknown } & Parameters<typeof expandBesideRun>[2]>([
        { shell: 'bash', role: 'Assignment', word: '$y', environment: { y: 'a  b *' }, shape: 1 },
        { shell: 'bash', role: 'Assignment', word: '{a,b}', shape: 1 },
        { shell: 'bash', role: 'Assignment', word: '~/a:~/b', environment: { HOME: '/h' }, shape: 1 },
        { shell: 'bash', role: 'Assignment', word: '$@', environment: { IFS: ':' }, operands: ['p', 'q'], shape: 1 },
        { shell: 'zsh', role: 'Assignment', word: '$@', environment: { IFS: ':' }, operands: ['p', 'q'], shape: 1 },
        { shell: 'bash', role: 'Heredoc', word: String.raw`"a" \"$y\" \$y ~/z * \q $@`, environment: { y: 'v w' }, operands: ['p', 'q'], shape: 1 },
        { shell: 'bash', role: 'VerbatimHeredoc', word: '$y', environment: { y: 'ink' }, shape: 1 },
        { shell: 'bash', role: 'Operand', word: '$y', environment: { y: 'a  b *' }, shape: 1 },
        { shell: 'bash', role: 'Pattern', word: '"a*"*', environment: { subject: 'a*b' }, shape: ['Strings'] },
        { shell: 'bash', role: 'Pattern', word: '"a*"*', environment: { subject: 'axb' }, shape: ['Strings'] },
        { shell: 'bash', role: 'Pattern', word: '$z', environment: { z: 'a*', subject: 'axb' }, shape: ['Strings'] },
        { shell: 'zsh', role: 'Pattern', word: '$z', environment: { z: 'a*', subject: 'axb' }, shape: 1 },
        { shell: 'bash', role: 'Redirect', word: '$y', environment: { y: 'a b' }, shape: { failed: 'Ambiguous' } },
        { shell: 'bash', role: 'Redirect', word: '{m,n}', shape: { failed: 'Ambiguous' } },
        { shell: 'zsh', role: 'Redirect', word: '{m,n}', shape: 2 },
        { shell: 'dash', role: 'Redirect', word: '$y', environment: { y: 'a b' }, shape: 1 },
        { shell: '/bin/sh', role: 'Redirect', word: '$y', environment: { y: 'a b' }, shape: 1 },
    ])(
        '$shell expands $word in $role position matching the real shell',
        Effect.fnUntraced(function* ({ shell, role, word, shape, ...options }) {
            const { before, after, ending } = {
                Assignment: { before: 'x=', after: '; rec "$x"', ending: '' },
                Heredoc: { before: 'rec <<EOF\n', after: '\nEOF\n', ending: '' },
                VerbatimHeredoc: { before: "rec <<'EOF'\n", after: '\nEOF\n', ending: '' },
                Operand: { before: 'rec <<< ', after: '', ending: '\n' },
                Pattern: { before: 'case "$subject" in ', after: ') rec true;; *) rec false;; esac', ending: '' },
                Redirect: { before: 'rec >', after: ' && rec [!r]*', ending: '' },
            }[role];
            const { expansion, records } = yield* expandBesideRun(shell, [before, word, after], options);
            assert.deepStrictEqual(
                [shapeOf(expansion), expansion.fields.map((field) => (role === 'Pattern' ? `${Option.getOrThrow(field.matches(options.environment?.['subject'] ?? ''))}` : `${Option.getOrThrow(field.text)}${ending}`))],
                [shape, Option.match(Array.last(records), { onNone: () => [], onSome: ({ args, input }) => (Array.isReadonlyArrayEmpty(args) ? [input] : args) })],
            );
        }),
    );

    it.effect(
        'hides redacted expressions from field text and formatting while the real shell receives them',
        Effect.fnUntraced(function* () {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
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
            const { expansion, records } = yield* expandBesideRun(shell, ['rec ', '~+', ''], { environment: { PWD: logical ? linked : '/' }, cwd: linked });
            assert.deepStrictEqual([expansion.fields.map(Struct.get('text')), records.map(Struct.get('args'))], [[Option.some(directory)], [[directory]]]);
        }),
    );

    it.effect.prop(
        'expands any composite word as the real shell does',
        { shell: Schema.Literals(['bash', 'zsh', '/bin/bash']), word: words, x: values, y: values, operands: Arbitrary.array(values, { maxLength: 3 }) },
        Effect.fnUntraced(function* ({ shell, word, x, y, operands }) {
            const { workspace } = yield* InstalledShell;
            const { expansion, exit, records, fits } = yield* expandBesideRun(shell, ['rec ', word, ''], { environment: { x, y, HOME: '/home/u' }, operands, cwd: workspace });
            assert.isTrue(fits, Formatter.format({ shell, word, x, y, operands, expansion, exit, records }));
        }, Effect.scoped),
        { arbitrary: { runs: 60, seed: 2026 } },
    );

    it.effect.prop(
        'resolves any path, and the directories before any glob, as POSIX resolves them',
        { directory: Arbitrary.array(segment, { maxLength: 4 }), leading: Schema.Literals(['', '/', '//']), target: Arbitrary.array(segment, { minLength: 1, maxLength: 5 }), trailing: Schema.Literals(['', '/']) },
        Effect.fnUntraced(function* ({ directory, leading, target, trailing }) {
            const base = `/${directory.join('/')}`;
            const path = `${leading}${target.join('/')}${trailing}`;
            const escapedPath = path.replaceAll(/[ \[\]]/gv, String.raw`\$&`);
            const [cwd, plain, glob] = yield* Effect.all([fieldOf(`'${base}'`), fieldOf(escapedPath), fieldOf(`${escapedPath}/*.png`)]);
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
            const [cwd, field] = yield* Effect.all([fieldOf('/work/art'), fieldOf(word)]);
            const resolved = field.resolve(cwd);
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
        'spans every descendant of $root, resolving $word against /work/art before or after',
        Effect.fnUntraced(function* ({ word, root, included, excluded }) {
            const [cwd, path] = yield* Effect.all([fieldOf('/work/art'), fieldOf(word)]);
            const trees = [path.resolve(cwd).subtree, Option.map(path.subtree, (tree) => tree.resolve(cwd))].map(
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
            const [cwd, field] = yield* Effect.all([fieldOf('/work/art'), fieldOf(word, startup)]);
            assert.deepStrictEqual(field.resolve(cwd).treeRoot, root);
        }),
    );

    it.effect(
        'spans no tree under an empty path',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual((yield* fieldOf("''")).subtree, Option.none());
        }),
    );
});
