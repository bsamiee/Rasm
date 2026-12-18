import { assert, layer } from '@effect/vitest';
import { Shell } from '@rasm/shell/shell';
import type { Script } from '@rasm/shell/syntax/script';
import { Arbitrary, Array, Effect, FileSystem, Formatter, Layer, Match, Option, Path, type PlatformError, Record, Redacted, Schema, type Scope, Struct, UndefinedOr } from 'effect';
import { InstalledDialects } from '#/installed-dialects';
import { RealShell } from '#/real-shell';

// --- [TYPES] ---------------------------------------------------------------------------

type Expansion = ReturnType<Script['expand']>['expansion'];
type Field = Extract<Expansion, { readonly _tag: 'Expanded' }>['fields'][number];
type FieldShape = 'known' | 'strings' | { readonly paths: Extract<Option.Option.Value<Field['matching']>, { readonly _tag: 'Paths' }>['unmatched'] } | { readonly prefix: string; readonly suffix: string };
type ExpansionShape = { readonly refused: Extract<Expansion, { readonly _tag: 'Refused' }>['origin']['_tag'] } | readonly FieldShape[];
type Recorded = Effect.Success<ReturnType<RealShell['Service']['run']>>['records'][number];
type ShellBinary = 'bash' | 'zsh' | '/bin/bash' | '/bin/sh' | 'dash';
interface ExpansionRow {
    readonly shell: ShellBinary;
    readonly word: string;
    readonly environment?: Readonly<Record<string, string>>;
    readonly operands?: readonly string[];
    readonly startup?: string;
    readonly shape: ExpansionShape;
    readonly lacking?: { readonly feature: Parameters<Script['dialect']['supports']>[0]; readonly shape: ExpansionShape; readonly exact?: boolean };
    readonly exact: boolean;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const known: FieldShape = 'known';
const strings: FieldShape = 'strings';
const anyUnknown: FieldShape = { prefix: '', suffix: '' };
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
const roles = {
    Assignment: { at: () => ['x=', '; rec "$x"'] as const, shown: (field: Field) => Option.getOrThrow(field.text), real: (records: readonly Recorded[]) => records.map(({ args }) => args[0] ?? '') },
    Heredoc: { at: () => ['rec <<EOF\n', '\nEOF\n'] as const, shown: (field: Field) => Option.getOrThrow(field.text), real: (records: readonly Recorded[]) => records.map(({ input }) => input) },
    VerbatimHeredoc: { at: () => ["rec <<'EOF'\n", '\nEOF\n'] as const, shown: (field: Field) => Option.getOrThrow(field.text), real: (records: readonly Recorded[]) => records.map(({ input }) => input) },
    Operand: { at: () => ['rec <<< ', ''] as const, shown: (field: Field) => Option.getOrThrow(field.text), real: (records: readonly Recorded[]) => records.map(({ input }) => input.slice(0, -1)) },
    Pattern: { at: (subject: string) => [`case '${subject}' in `, ') rec y;; *) rec n;; esac'] as const, shown: (field: Field, subject: string) => (Option.getOrThrow(field.matches(subject)) ? 'y' : 'n'), real: (records: readonly Recorded[]) => records.map(({ args }) => args[0] ?? '') },
    Redirect: { at: () => ['rec >', '; rec *'] as const, shown: (field: Field) => Option.getOrThrow(field.text), real: (records: readonly Recorded[]) => (records.length === 2 ? (records[1]?.args ?? []).filter((name) => name !== 'record') : []) },
} as const;
const startupEnvironment = {
    bash: (realShell, lines) => Effect.map(realShell.writeStartup(lines), (BASH_ENV) => ({ BASH_ENV })),
    '/bin/bash': (realShell, lines) => Effect.map(realShell.writeStartup(lines), (BASH_ENV) => ({ BASH_ENV })),
    zsh: (realShell, lines) => Effect.map(realShell.writeZshenv(lines), (ZDOTDIR) => ({ ZDOTDIR })),
    '/bin/sh': () => Effect.die('startup unsupported for /bin/sh'),
    dash: () => Effect.die('startup unsupported for dash'),
} as const satisfies Record<ShellBinary, (realShell: RealShell['Service'], lines: string) => Effect.Effect<Readonly<Record<string, string>>, PlatformError.PlatformError, Scope.Scope>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const shapeOf = (expansion: Expansion): ExpansionShape =>
    Match.valueTags(expansion, {
        Refused: ({ origin }) => ({ refused: origin._tag }),
        Expanded: ({ fields }) =>
            fields.map((field): FieldShape =>
                Option.match(field.text, {
                    onSome: () => known,
                    onNone: () => Option.match(field.matching, { onSome: Match.typeTags<Option.Option.Value<Field['matching']>>()({ Paths: ({ unmatched }) => ({ paths: unmatched }), Strings: () => strings }), onNone: () => ({ prefix: field.prefix, suffix: field.suffix }) }),
                }),
            ),
    });

const covers = (field: Field, real: string) => real.startsWith(field.prefix) && real.endsWith(field.suffix) && (Option.getOrElse(field.matches(real), () => true) || field.pieces.map((piece) => (piece._tag === 'Text' || piece._tag === 'Wild' ? piece.text : '')).join('') === real);

const aligned = (fields: readonly Field[], reals: readonly string[]): boolean =>
    Option.match(Array.head(fields), {
        onNone: () => reals.length === 0,
        onSome: (field) => (Option.isSome(field.text) ? reals[0] !== undefined && covers(field, reals[0]) && aligned(fields.slice(1), reals.slice(1)) : Array.range(0, reals.length).some((taken) => reals.slice(0, taken).every((real) => covers(field, real)) && aligned(fields.slice(1), reals.slice(taken)))),
    });

const fitsReal = (expansion: Expansion, records: readonly Recorded[]) =>
    expansion._tag === 'Refused'
        ? records.length === 0
        : Option.match(Array.head(records), { onNone: () => expansion.refusals.length > 0, onSome: ({ args }) => (expansion.exact ? expansion.fields.length === args.length && Array.zip(expansion.fields, args).every(([field, real]) => covers(field, real)) : aligned(expansion.fields, args)) });

const evaluateWithShell = Effect.fnUntraced(function* (kind: ShellBinary, source: string, at: { readonly environment?: Readonly<Record<string, string>>; readonly operands?: readonly string[]; readonly startup?: string; readonly cwd?: string }) {
    const [shell, realShell, { named, probe }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
    const started = yield* UndefinedOr.match(at.startup, { onUndefined: () => Effect.succeed({}), onDefined: (lines) => startupEnvironment[kind](realShell, lines) });
    const environment = { ...started, ...at.environment };
    const dialect = at.startup === undefined && at.environment === undefined && kind !== '/bin/bash' ? named[kind] : yield* probe(kind, environment);
    const script = yield* shell.read(source, { dialect, operands: at.operands ?? [], ...(at.cwd !== undefined && { cwd: at.cwd }) });
    const { records } = yield* realShell.run(script.argv(...(at.operands ?? [])), environment, at.cwd);
    return { script, records };
}, Effect.scoped);

const wordExpansionAt = (script: Script, start: number) => script.expand(Option.getOrThrow(Array.findLast(script.tree.nodes('Word'), (node) => node.start === start))).expansion;

const expandArgument = Effect.fnUntraced(function* ({ shell, word, ...at }: Omit<ExpansionRow, 'shape' | 'lacking' | 'exact'>) {
    const { script, records } = yield* evaluateWithShell(shell, `rec ${word}`, { ...at, cwd: (yield* RealShell).workspace });
    return { expansion: wordExpansionAt(script, 4), dialect: script.dialect, records };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.effectContext(InstalledDialects.open), { excludeTestServices: true })('expansion', (it) => {
    it.effect.each<ExpansionRow>([
        { shell: 'bash', word: String.raw`a"b c"'d'\ e`, shape: [known], exact: true },
        { shell: 'bash', word: String.raw`"a\$b\\c\d\"e"`, shape: [known], exact: true },
        { shell: 'bash', word: String.raw`$'\u00410'`, shape: [known], exact: true },
        { shell: '/bin/bash', word: String.raw`$'\u00410'`, shape: [known], exact: true },
        ...Record.values(RealShell.charsets).flatMap((environment): readonly ExpansionRow[] => [
            { shell: 'bash', word: String.raw`$'\x4g\101\cA\e\q\U0001F600'`, environment, shape: [known], exact: true },
            { shell: 'zsh', word: String.raw`$'\x4g\101\C-a\e\q\U0001F600'`, environment, shape: [known], lacking: { feature: 'wide', shape: { refused: 'Bytes' } }, exact: true },
        ]),
        { shell: 'bash', word: String.raw`$'a\0b'c`, shape: [known], exact: true },
        { shell: 'bash', word: String.raw`$'\xff'`, shape: [anyUnknown], exact: true },
        { shell: 'bash', word: '$x', environment: { x: 'a b' }, shape: [known, known], exact: true },
        { shell: 'zsh', word: '$x', environment: { x: 'a b' }, shape: [known], exact: true },
        { shell: 'bash', word: '$x', environment: { x: 'a:b c' }, startup: 'IFS=:', shape: [known, known], exact: true },
        { shell: 'bash', word: '$x', environment: { x: 'a :b::c' }, startup: "IFS=' :'", shape: [known, known, known, known], exact: true },
        { shell: 'bash', word: '/tmp/$x', startup: 'x=changed', shape: [{ prefix: '/tmp/', suffix: '' }, anyUnknown], exact: false },
        { shell: 'zsh', word: '"/tmp/$x/y"', startup: 'x=changed', shape: [{ prefix: '/tmp/', suffix: '/y' }], exact: true },
        { shell: 'bash', word: '$nope', shape: [], exact: true },
        { shell: 'bash', word: '"$nope"', shape: [known], exact: true },
        { shell: 'bash', word: '"$nope"', startup: 'set -u', shape: { refused: 'Variable' }, exact: true },
        { shell: 'bash', word: '"$x"', startup: 'set -u', environment: { x: '' }, shape: [known], exact: true },
        { shell: 'bash', word: `\${X:-/safe}/y`, environment: { X: '' }, shape: [known], exact: true },
        { shell: 'bash', word: `\${X-/safe}/y`, environment: { X: '' }, shape: [known], exact: true },
        { shell: 'bash', word: `\${5:-a b}`, shape: [known, known], exact: true },
        { shell: 'bash', word: `"\${u:-'a'}"\${u-"b c"}`, shape: [known], exact: true },
        { shell: 'bash', word: `\${x:=v}$x`, environment: { x: '' }, shape: [known], exact: true },
        { shell: 'bash', word: `\${x:+set}`, environment: { x: '' }, shape: [], exact: true },
        { shell: 'bash', word: `\${x?m}\${u:?}`, environment: { x: 'v' }, shape: { refused: 'Variable' }, exact: true },
        { shell: 'zsh', word: `\${x:?}`, environment: { x: '' }, shape: { refused: 'Variable' }, exact: true },
        { shell: 'bash', word: `\${#x}.\${x:t}`, environment: { x: 'abc' }, shape: [known], exact: true },
        { shell: 'bash', word: `\${x#*/}.\${x##*/}.\${x%/*}.\${x%%/*}`, environment: { x: 'a/b/c' }, shape: [known], exact: true },
        { shell: 'bash', word: `\${x/b/B}.\${x//b/B}.\${x/#a/A}.\${x/%b/B}.\${x/b*/Z}.\${x//[bc]/Z}.\${x/b/<&>}`, environment: { x: 'abcb' }, shape: [known], exact: true },
        { shell: '/bin/bash', word: `\${x/b/<&>}`, environment: { x: 'abcb' }, shape: [known], exact: true },
        { shell: 'bash', word: `\${x^^}\${x,}\${x^}`, environment: { x: 'aBc' }, shape: [known], exact: true },
        { shell: '/bin/bash', word: `\${x^^}`, environment: { x: 'aBc' }, shape: [known], lacking: { feature: 'casing', shape: { refused: 'Unsupported' } }, exact: true },
        { shell: 'bash', word: `\${x:1:-1}\${x: -2}`, environment: { x: 'abcd' }, shape: [known], exact: true },
        { shell: '/bin/bash', word: `\${x:1:-1}`, environment: { x: 'abcd' }, shape: [known], lacking: { feature: 'negative', shape: { refused: 'Arithmetic' } }, exact: true },
        { shell: 'zsh', word: `\${x:h:r}.\${x:e}.\${x:u}`, environment: { x: '/a/b.c' }, shape: [known], exact: true },
        { shell: 'zsh', word: '$x:t:r.$x:/bin', environment: { x: '/a/b.c' }, shape: [known], exact: true },
        { shell: 'zsh', word: `\${x:h}.\${y:a}`, environment: { x: 'b.c', y: '../a/./b' }, shape: [known], exact: true },
        { shell: 'zsh', word: `\${(U)x}\${+x}\${+nope}`, environment: { x: 'aBc' }, shape: [known], exact: true },
        { shell: 'zsh', word: `\${(j.,.)@}`, operands: ['a', '', 'b c'], shape: [known], exact: true },
        { shell: 'zsh', word: `\${(s.:.)x}`, environment: { x: 'a::b:' }, shape: [known, known], exact: true },
        { shell: 'zsh', word: `"\${(s.:.)x}"`, environment: { x: 'a::b:' }, shape: [known, known, known], exact: true },
        { shell: 'zsh', word: `"\${(@s.:.)x}"`, environment: { x: 'a::b:' }, shape: [known, known, known, known], exact: true },
        { shell: 'zsh', word: `\${(f)x}`, environment: { x: 'l1\nl2' }, shape: [known, known], exact: true },
        { shell: 'bash', word: '"$@"', operands: ['a b', '', 'c'], shape: [known, known, known], exact: true },
        { shell: 'bash', word: '$@', operands: ['a b', '', 'c'], shape: [known, known, known], exact: true },
        { shell: 'zsh', word: '$@', operands: ['a b', '', 'c'], shape: [known, known], exact: true },
        { shell: 'bash', word: '"$*"', operands: ['a b', '', 'c'], shape: [known], exact: true },
        { shell: 'bash', word: '"x$@y"', operands: ['1', '2'], shape: [known, known], exact: true },
        { shell: 'bash', word: '"$@"', shape: [], exact: true },
        { shell: '/bin/bash', word: `"\${*}"\${y##*/}`, environment: { y: ' ' }, shape: [known], lacking: { feature: 'leadingNulls', shape: [] }, exact: true },
        { shell: '/bin/sh', word: `""\${y}""`, environment: { y: ' ' }, shape: [known, known], lacking: { feature: 'leadingNulls', shape: [known] }, exact: true },
        { shell: 'bash', word: `""\${y}""`, environment: { y: ' ' }, shape: [known, known], exact: true },
        { shell: '/bin/sh', word: `a\${y}"\${x}"`, environment: { x: '', y: ' ' }, shape: [known, known], lacking: { feature: 'expandedNulls', shape: [known] }, exact: true },
        { shell: 'dash', word: `"$@"\${y}`, environment: { y: '' }, operands: ['a', ''], shape: [known, known], lacking: { feature: 'listNulls', shape: [known] }, exact: true },
        { shell: 'dash', word: `"$@"\${y}`, environment: { y: '  ' }, operands: ['a'], shape: [known], lacking: { feature: 'listSpaces', shape: [known, known] }, exact: true },
        { shell: 'bash', word: '$@', startup: 'IFS=:', operands: ['a', ':b'], shape: [known, known, known], lacking: { feature: 'ifsJoin', shape: [known, known] }, exact: true },
        { shell: 'bash', word: `\${@:-x}`, shape: [known], exact: true },
        { shell: 'bash', word: '$#.$0.$?', operands: ['a', 'b'], shape: [known], exact: true },
        { shell: 'bash', word: `"\${@:2}"`, operands: ['a', 'b', 'c'], shape: [known, known], exact: true },
        { shell: 'zsh', word: `\${@:0:1}.\${@[1]}`, operands: ['a b', 'c'], shape: [known], exact: true },
        { shell: 'zsh', word: `\${@[0]}.\${@[1]}`, operands: ['a', 'b'], startup: 'setopt ksharrays', shape: [known], exact: true },
        { shell: 'bash', word: '~/x', environment: { HOME: '/h' }, shape: [known], exact: true },
        { shell: 'zsh', word: "~+'*'", shape: [{ prefix: '', suffix: '*' }], exact: true },
        { shell: 'bash', word: "~+'*'", shape: [known], exact: true },
        { shell: 'bash', word: '~-', shape: [known], exact: true },
        { shell: 'zsh', word: '~-', shape: [anyUnknown], exact: true },
        { shell: 'bash', word: '~root', shape: [anyUnknown], exact: true },
        { shell: 'zsh', word: '~nosuch/x', shape: [{ prefix: '', suffix: '/x' }], exact: true },
        { shell: 'bash', word: '~"/x"', environment: { HOME: '/h' }, shape: [known], exact: true },
        { shell: 'bash', word: 'a=~/x:~/y', environment: { HOME: '/h' }, shape: [known], exact: true },
        { shell: '/bin/sh', word: 'a=~/x', environment: { HOME: '/h' }, shape: [known], exact: true },
        { shell: 'bash', word: '{,c}', shape: [known], exact: true },
        { shell: 'zsh', word: '{,c}', shape: [known, known], exact: true },
        { shell: 'dash', word: '{a,b}', shape: [known], exact: true },
        { shell: 'zsh', word: `{a,b}\${@}`, operands: ['', ' '], shape: [anyUnknown], exact: false },
        { shell: 'bash', word: 'x{Z..a}', shape: [known, known, known, known, known, known, known, known], exact: true },
        { shell: 'zsh', word: '{Z..a}', shape: [known, known, known, known, known, known, known, known], exact: true },
        { shell: 'bash', word: '{01..03}', shape: [known, known, known], exact: true },
        { shell: '/bin/bash', word: '{01..03}', shape: [known, known, known], exact: true },
        { shell: 'bash', word: '{a..e..2}', shape: [known, known, known], exact: true },
        { shell: '/bin/bash', word: '{1..5..2}', shape: [known, known, known], lacking: { feature: 'steps', shape: [known] }, exact: true },
        { shell: 'zsh', word: '{a..e..2}', shape: [known], exact: true },
        { shell: 'zsh', word: '{1..3..0}', shape: [anyUnknown], exact: false },
        { shell: 'bash', word: '{1..3..-1}', shape: [known, known, known], exact: true },
        { shell: 'bash', word: 'x{1,2}{a,b}{a}', shape: [known, known, known, known], exact: true },
        { shell: 'bash', word: '$((y=4))$y.$((x+1)).$((2**62*4)).$((16#ff)).$((64#@)).$((010))', environment: { x: '2' }, shape: [known], exact: true },
        { shell: 'bash', word: '$((1<<64)).$((1<<-1)).$((-8>>1)).$((5|3)).$((5^3)).$((~5)).$((7/-2)).$((-7%3))', shape: [known], exact: true },
        { shell: 'bash', word: '$((0&&(a=1)))$a.$((1||(a=2)))$a.$((0?(a=3):(a=4)))$a', shape: [known], exact: true },
        { shell: 'zsh', word: '$((x=1,x&&=0,x)).$((010)).$((0b101))', shape: [known], exact: true },
        { shell: 'dash', word: `\${x#a}$((1<<2))$y`, environment: { x: 'ab', y: 'c d' }, shape: [known, known], exact: true },
        { shell: 'bash', word: '$((x))', environment: { x: '1+2' }, shape: [anyUnknown], exact: false },
        { shell: 'bash', word: '$((x))', environment: { x: 'y', y: 'x' }, shape: { refused: 'Arithmetic' }, exact: true },
        { shell: 'bash', word: '$((1/0))', shape: { refused: 'Arithmetic' }, exact: true },
        { shell: 'bash', word: '$((2**-1))', shape: { refused: 'Arithmetic' }, exact: true },
        { shell: 'bash', word: '$((08))', shape: { refused: 'Arithmetic' }, exact: true },
        { shell: 'bash', word: `"$(printf 'a b')"`, shape: [anyUnknown], exact: true },
        { shell: 'bash', word: `$(printf 'a b')`, shape: [anyUnknown], exact: false },
        { shell: 'bash', word: '<(:)', shape: [anyUnknown], exact: true },
        { shell: '/bin/bash', word: 'x"$(printf %s "{a,b}")"', shape: [{ prefix: 'x', suffix: '' }], lacking: { feature: 'commandQuotes', shape: [anyUnknown], exact: false }, exact: true },
        { shell: '/bin/bash', word: `"$(printf %s '{a,b}' {c,d})"`, shape: [anyUnknown], exact: true },
        { shell: 'bash', word: `"\${u:-"{a,b}"}"`, shape: [known], lacking: { feature: 'parameterQuotes', shape: [known, known] }, exact: true },
        { shell: 'zsh', word: `"\${u:-"{a,b}"}"`, shape: [known], lacking: { feature: 'parameterQuotes', shape: [known, known] }, exact: true },
        { shell: '/bin/bash', word: `x"\${u:+"{a,b}"y"{c,d}"}"`, environment: { u: 'v' }, shape: [known], lacking: { feature: 'parameterQuotes', shape: [known, known, known, known] }, exact: true },
        { shell: 'bash', word: `"\${u#"{a,v}"}"\${u/v/"{c,d}"}`, environment: { u: 'va' }, shape: [known], lacking: { feature: 'parameterQuotes', shape: [known, known] }, exact: true },
        { shell: 'bash', word: `"\${u:-\${w:-"{a,b}"}}"`, environment: { u: 'v' }, shape: [known], lacking: { feature: 'parameterQuotes', shape: [known, known] }, exact: true },
        { shell: 'bash', word: `"\${u:+"'{a,b}'"}"`, environment: { u: 'v' }, shape: [known], lacking: { feature: 'parameterQuotes', shape: [anyUnknown], exact: false }, exact: true },
        { shell: 'zsh', word: '=nosuch', shape: [anyUnknown], exact: true },
        { shell: 'zsh', word: '=rec', startup: 'setopt noequals', shape: [known], exact: true },
        { shell: 'zsh', word: `\${u:-=rec}`, shape: [anyUnknown], exact: true },
        { shell: 'zsh', word: '$@=rec', operands: ['a', ''], shape: [known, anyUnknown], exact: true },
        { shell: 'zsh', word: '""=rec', shape: [anyUnknown], exact: true },
        { shell: 'zsh', word: '$x"="rec', environment: { x: '' }, shape: [known], exact: true },
        { shell: 'bash', word: '*.txt', shape: [{ paths: 'Kept' }], exact: false },
        { shell: 'bash', word: '*.zz', startup: 'shopt -s nullglob', shape: [{ paths: 'Dropped' }], exact: false },
        { shell: 'bash', word: '*.zz', startup: 'shopt -s nullglob failglob', shape: [{ paths: 'Refused' }], exact: false },
        { shell: 'zsh', word: '*.zz', shape: [{ paths: 'Refused' }], exact: false },
        { shell: 'zsh', word: '*.zz', startup: 'setopt nonomatch', shape: [{ paths: 'Kept' }], exact: false },
        { shell: 'zsh', word: '*.zz', startup: 'setopt nullglob', shape: [{ paths: 'Dropped' }], exact: false },
        { shell: 'bash', word: String.raw`"*".txt\*`, shape: [known], exact: true },
        { shell: 'bash', word: '$g', environment: { g: '*.txt' }, shape: [{ paths: 'Kept' }], exact: false },
        { shell: 'zsh', word: '$g', environment: { g: '*.txt' }, shape: [known], exact: true },
        { shell: 'zsh', word: `\${~g}`, environment: { g: '*.txt' }, shape: [{ paths: 'Refused' }], exact: false },
        { shell: 'bash', word: '**/*.txt', shape: [{ paths: 'Kept' }], exact: false },
        { shell: 'bash', word: '**/*.txt', startup: 'shopt -s globstar', shape: [{ paths: 'Kept' }], exact: false },
        { shell: 'bash', word: '*.txt', startup: 'shopt -s dotglob', shape: [{ paths: 'Kept' }], exact: false },
        { shell: '/bin/bash', word: '.*', shape: [{ paths: 'Kept' }], exact: false },
        { shell: 'bash', word: '*.txt', startup: 'set -f', shape: [known], exact: true },
        { shell: 'zsh', word: '*(.)', shape: [{ paths: 'Refused' }], exact: false },
    ])(
        '$shell expands $word matching the real shell with exact=$exact',
        Effect.fnUntraced(function* ({ shape, lacking, exact, ...row }) {
            const { expansion, dialect, records } = yield* expandArgument(row);
            const [expected, exactly] = UndefinedOr.match(lacking, { onUndefined: () => [shape, exact] as const, onDefined: ({ feature, shape: otherwise, exact: inexact = exact }) => (dialect.supports(feature) ? ([shape, exact] as const) : ([otherwise, inexact] as const)) });
            assert.deepStrictEqual([shapeOf(expansion), expansion._tag === 'Refused' || expansion.exact, fitsReal(expansion, records)], [expected, exactly, true], Formatter.format({ expansion, features: dialect.features, records: records.map(({ args }) => args) }));
        }),
    );

    it.effect.each<{ readonly shell: ShellBinary; readonly role: keyof typeof roles; readonly word: string; readonly environment?: Readonly<Record<string, string>>; readonly operands?: readonly string[]; readonly subject?: string; readonly shape: ExpansionShape }>([
        { shell: 'bash', role: 'Assignment', word: '$y', environment: { y: 'a  b *' }, shape: [known] },
        { shell: 'bash', role: 'Assignment', word: '{a,b}', shape: [known] },
        { shell: 'bash', role: 'Assignment', word: '~/a:~/b', environment: { HOME: '/h' }, shape: [known] },
        { shell: 'bash', role: 'Assignment', word: '$@', environment: { IFS: ':' }, operands: ['p', 'q'], shape: [known] },
        { shell: 'zsh', role: 'Assignment', word: '$@', environment: { IFS: ':' }, operands: ['p', 'q'], shape: [known] },
        { shell: 'bash', role: 'Heredoc', word: String.raw`"a" \"$y\" \$y ~/z * \q $@`, environment: { y: 'v w' }, operands: ['p', 'q'], shape: [known] },
        { shell: 'bash', role: 'VerbatimHeredoc', word: '$y', environment: { y: 'ink' }, shape: [known] },
        { shell: 'bash', role: 'Operand', word: '$y', environment: { y: 'a  b *' }, shape: [known] },
        { shell: 'bash', role: 'Pattern', word: '"a*"*', subject: 'a*b', shape: [strings] },
        { shell: 'bash', role: 'Pattern', word: '"a*"*', subject: 'axb', shape: [strings] },
        { shell: 'bash', role: 'Pattern', word: '$z', environment: { z: 'a*' }, subject: 'axb', shape: [strings] },
        { shell: 'zsh', role: 'Pattern', word: '$z', environment: { z: 'a*' }, subject: 'axb', shape: [known] },
        { shell: 'bash', role: 'Redirect', word: '$y', environment: { y: 'a b' }, shape: { refused: 'Ambiguous' } },
        { shell: 'bash', role: 'Redirect', word: '{m,n}', shape: { refused: 'Ambiguous' } },
        { shell: 'zsh', role: 'Redirect', word: '{m,n}', shape: [known, known] },
        { shell: 'dash', role: 'Redirect', word: '$y', environment: { y: 'a b' }, shape: [known] },
        { shell: '/bin/sh', role: 'Redirect', word: '$y', environment: { y: 'a b' }, shape: [known] },
    ])(
        '$shell expands $word in $role position matching the real shell',
        Effect.fnUntraced(function* ({ shell, role, word, subject = '', shape, ...at }) {
            const [before, after] = roles[role].at(subject);
            const { script, records } = yield* evaluateWithShell(shell, `${before}${word}${after}`, at);
            const expansion = wordExpansionAt(script, before.length);
            assert.deepStrictEqual([shapeOf(expansion), expansion._tag === 'Refused' ? [] : expansion.fields.map((field) => roles[role].shown(field, subject))], [shape, roles[role].real(records)]);
        }),
    );

    it.effect(
        'preserves trailing suffix after an extended-glob group whose alternatives the real shell resolves',
        Effect.fnUntraced(function* () {
            const { expansion, records } = yield* expandArgument({ shell: 'bash', word: '@(a|b).txt', startup: 'shopt -s extglob' });
            assert.deepStrictEqual(shapeOf(expansion), [anyUnknown, { prefix: '', suffix: '.txt' }]);
            assert.strictEqual(expansion._tag === 'Expanded' && expansion.exact, false);
            assert.deepStrictEqual(records.map(Struct.get('args')), [['a.txt', 'b.txt']]);
            assert.isTrue(fitsReal(expansion, records));
        }),
    );

    it.effect(
        'expands redacted holes to secret pieces hidden from field text and formatting while passing values to the real shell',
        Effect.fnUntraced(function* () {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const script = yield* shell.script(named.bash)`rec ${Redacted.make('hunter2')} "a${Redacted.make('b c')}"`;
            const operands = script.tree.syntax.stmts[0]?.cmd?.type === 'CallExpr' ? script.tree.syntax.stmts[0].cmd.args.slice(1) : [];
            const fields = operands.flatMap((word) => Match.valueTags(script.expand(word).expansion, { Expanded: (expansion) => expansion.fields, Refused: () => [] }));
            const { records } = yield* realShell.run(script.argv());
            assert.deepStrictEqual(
                [fields.map((field) => [Option.isNone(field.text), field.pieces.map(Struct.get('_tag'))]), fields.some((field) => /b c|hunter2/v.test(Formatter.format(field))), records.map(({ args }) => args)],
                [
                    [
                        [true, ['Secret']],
                        [true, ['Secret']],
                    ],
                    false,
                    [['hunter2', 'ab c']],
                ],
            );
        }),
    );

    it.effect.each([
        { dialect: 'bash', logical: true },
        { dialect: 'zsh', logical: false },
    ] as const)(
        '$dialect expands ~+ to logical PWD when logical=$logical and physical path otherwise',
        Effect.fnUntraced(function* ({ dialect, logical }) {
            const [shell, realShell, fs, path, { probe }] = yield* Effect.all([Shell, RealShell, FileSystem.FileSystem, Path.Path, InstalledDialects]);
            const linked = path.join(yield* fs.makeTempDirectoryScoped(), 'linked');
            yield* fs.symlink(realShell.workspace, linked);
            const physical = yield* fs.realPath(linked);
            const environment = { PWD: logical ? linked : '/' };
            const script = yield* shell.read('rec ~+', { dialect: yield* probe(dialect, environment), cwd: linked });
            const { records } = yield* realShell.run(script.argv(), environment, linked);
            const expansion = wordExpansionAt(script, 4);
            const expected = logical ? linked : physical;
            assert.deepStrictEqual([linked === physical, expansion._tag === 'Expanded' ? expansion.fields.map((field) => field.text) : [], records.map(({ args }) => args)], [false, [Option.some(expected)], [[expected]]]);
        }, Effect.scoped),
    );

    it.effect.prop(
        'expands any composite word of quotes, parameters, refusals, braces, globs, arithmetic, equals, and tildes consistently with the real shell',
        { shell: Schema.Literals(['bash', 'zsh', '/bin/bash']), word: words, x: values, y: values, operands: Arbitrary.array(values, { maxLength: 3 }) },
        Effect.fnUntraced(function* ({ shell, word, x, y, operands }) {
            const { expansion, records } = yield* expandArgument({ shell, word, environment: { x, y, HOME: '/home/u' }, operands });
            assert.isTrue(fitsReal(expansion, records), Formatter.format({ shell, word, x, y, operands, expansion, records: records.map(({ args }) => args) }));
        }),
        { arbitrary: { runs: 60, seed: 2026 } },
    );
});
