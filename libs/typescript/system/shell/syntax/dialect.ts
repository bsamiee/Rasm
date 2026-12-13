import { run } from '@rasm/process/child/run';
import { Array, Data, type Duration, Effect, Function, Match, Option, pipe, Predicate, Record, String, Struct } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import { type CallExpr, type CmdSubst, type DblQuoted, type File, LangVariant, type ParamExp, type Word, type WordPart } from 'sh-syntax';
import { ShellError } from '#/errors';
import { Expansion } from '#/evaluation/expansion';
import { Scope } from '#/evaluation/scope';

// --- [TYPES] ---------------------------------------------------------------------------

type Setting = Predicate.Predicate<ReadonlySet<string>>;
type Pair = readonly [name: string, value: string];
type ShellName = 'zsh' | 'bash' | 'sh';
type ShellFamily = 'zsh' | 'sh';
type Feature = 'casing' | 'steps' | 'padding' | 'unicode' | 'wide' | 'narrow' | 'negative' | 'transforms' | 'nulls' | 'leadingNulls' | 'adjacentNulls' | 'expandedNulls' | 'listNulls' | 'listSpaces' | 'ifsJoin' | 'quotedArithmetic' | 'commandQuotes' | 'parameterQuotes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const sentinel = { format: globalThis.String.raw`\0shell-probe\n\0`, text: '\0shell-probe\n\0' } as const;
const features: Record.ReadonlyRecord<Feature, readonly [string, string]> = {
    casing: ['x=aB; printf %s "${x^}"', 'AB'],
    steps: ['printf %s {1..5..2}', '135'],
    padding: ['printf %s {01..02}', '0102'],
    unicode: [globalThis.String.raw`printf %s $'\u0041'`, 'A'],
    wide: [globalThis.String.raw`printf %s $'\u0080'`, '\u0080'],
    narrow: [globalThis.String.raw`printf narrow; x=$'\u0080'; [ "$x" = '\u0080' ] || printf %s "$x"`, 'narrow'],
    negative: ['x=abc; printf %s "${x:0:-1}"', 'ab'],
    transforms: ['x=a; printf %s "${x@Q}"', "'a'"],
    nulls: [`setopt shwordsplit 2>/dev/null; x=' '; printf '<%s>' a\${x}""`, '<a><>'],
    leadingNulls: [`setopt shwordsplit 2>/dev/null; x=' '; printf '<%s>' ""\${x}a`, '<><a>'],
    adjacentNulls: [`set -- ''; printf %s a"$@""$*"`, 'a'],
    expandedNulls: [`setopt shwordsplit 2>/dev/null; x=' ' y=; printf '<%s>' a\${x}"$y"`, '<a><>'],
    listNulls: [`set -- a ''; y=; printf '<%s>' "$@"$y`, '<a><>'],
    listSpaces: [`setopt shwordsplit 2>/dev/null; set -- a; x='  '; printf '<%s>' "$@"$x`, '<a>'],
    ifsJoin: ['setopt shwordsplit 2>/dev/null; IFS=:; set -- a :b; set -- $@; printf %s $#', '3'],
    quotedArithmetic: ['printf %s $(( "1" + 1 ))', '2'],
    commandQuotes: ['printf %s "$(printf %s "{a,b}")"', '{a,b}'],
    parameterQuotes: ['u=; printf %s "${u:-"{a,b}"}"', '{a,b}'],
} as const;
const shells: Record.ReadonlyRecord<ShellName, { readonly variant: LangVariant; readonly names: ShellFamily; readonly implied: readonly string[] }> = {
    zsh: { variant: LangVariant.LangZsh, names: 'zsh', implied: [] },
    bash: { variant: LangVariant.LangBash, names: 'sh', implied: [] },
    sh: { variant: LangVariant.LangPOSIX, names: 'sh', implied: ['posix'] },
};

// --- [MODELS] --------------------------------------------------------------------------

class Dialect extends Data.Class<{
    readonly binary: string;
    readonly variant: LangVariant;
    readonly environment: Record.ReadonlyRecord<string, string>;
    readonly features: ReadonlySet<Feature>;
    readonly options: Record.ReadonlyRecord<keyof typeof options, boolean>;
    readonly builtins: ReadonlySet<string>;
    readonly aliases: ReadonlyMap<string, { readonly text: string; readonly global: boolean }>;
    readonly suffixes: ReadonlyMap<string, string>;
    readonly variables: ReadonlyMap<string, Option.Option<string>>;
    readonly parameters: ReadonlyMap<string, ReadonlySet<string>>;
}> {
    // --- [READING]

    get zsh(): boolean {
        return this.variant === LangVariant.LangZsh;
    }

    supports(feature: Feature): boolean {
        return this.features.has(feature);
    }

    exposed(parts: readonly WordPart[]): readonly { readonly quoted: DblQuoted; readonly within: (CmdSubst | ParamExp)['type'] }[] {
        return this.options.braceexpand && (!this.supports('parameterQuotes') || !this.supports('commandQuotes')) ? parts.flatMap((part) => (part.type === 'DblQuoted' ? part.parts.flatMap((inner) => expose(inner, this)) : [])) : [];
    }

    alias(name: string, command: boolean): Option.Option<string> {
        return this.options.aliases
            ? pipe(
                  Option.fromUndefinedOr(this.aliases.get(name)),
                  Option.filter(({ global }) => global || command),
                  Option.map(Struct.get('text')),
                  Option.orElse(() =>
                      command
                          ? pipe(
                                String.lastIndexOf(name, '.'),
                                Option.flatMap((dot) => Option.fromUndefinedOr(this.suffixes.get(name.slice(dot + 1)))),
                                Option.map((program) => `${program} ${name}`),
                            )
                          : Option.none(),
                  ),
              )
            : Option.none();
    }

    // --- [CONSTRUCTION]

    static posix(binary: string, environment: Record.ReadonlyRecord<string, string>): Dialect {
        return new Dialect({ binary, variant: shells.sh.variant, environment, features: new Set(), options: optionsOf('sh', []), builtins: new Set(), aliases: new Map(), suffixes: new Map(), variables: new Map(), parameters: new Map() });
    }

    static readonly probe = (parse: (source: string, dialect: Dialect) => Effect.Effect<File, ShellError>) =>
        Effect.fnUntraced(function* (at: { readonly shell: string; readonly environment: Record.ReadonlyRecord<string, string>; readonly source?: string; readonly timeout?: Duration.Input }): Effect.fn.Return<Dialect, ShellError, ChildProcessSpawner.ChildProcessSpawner> {
            const printed = yield* run(
                [
                    at.shell,
                    '-c',
                    `[ -z "$1" ] || . "$1"
printf "$2"
shift 2
printf 'shell\\0%s\\0\\0' "\${ZSH_VERSION:+zsh}\${BASH_VERSION:+bash}"
while [ -n "$1" ]; do printf 'feature\\0%s\\0%s\\0' "$1" "$( (eval "$1") 2>/dev/null )"; shift; done
shift
case \${ZSH_VERSION:+z} in
z) eval '
printf "builtin\\0%s\\0\\0" "\${(@k)builtins[@]}"
printf "option\\0%s\\0%s\\0" "\${(@kv)options[@]}"
printf "alias\\0%s\\0%s\\0" "\${(@kv)aliases[@]}"
printf "global\\0%s\\0%s\\0" "\${(@kv)galiases[@]}"
printf "suffix\\0%s\\0%s\\0" "\${(@kv)saliases[@]}"
printf "variable\\0%s\\0%s\\0" "\${(@kv)parameters[@]}"
while [ "$#" -gt 0 ]; do printf "value\\0%s\\0%s\\0" "$1" "\${(P)+1}\${\${(P)1-}//\${(#):-0}}"; shift; done
' ;;
*) if [ -n "\${BASH_VERSION:-}" ] && b=$(builtin enable 2>/dev/null); then printf 'builtin\\0\\0%s\\0' "$b"
else for b in : . [ alias bg break builtin cd chdir command continue echo eval exec exit export false fc fg getopts hash jobs kill local popd printf pushd pwd read readonly return set shift source test times trap true type typeset ulimit umask unalias unset wait; do case $(unalias "$b" 2>/dev/null; unset -f "$b" 2>/dev/null; command -v -- "$b" 2>/dev/null) in */*|'') ;; *) printf 'builtin\\0%s\\0\\0' "$b" ;; esac; done
fi
printf 'option\\0\\0'; { set -o; shopt; } 2>/dev/null; printf '\\0variable\\0\\0'; set; printf '\\0alias\\0\\0'; alias; printf '\\0'
while [ "$#" -gt 0 ]; do eval "printf 'value\\\\0%s\\\\0%s\\\\0' \\"\\$1\\" \\"\\\${$1+1}\\\${$1-}\\""; shift; done ;;
esac`,
                    at.shell,
                    at.source ?? '',
                    sentinel.format,
                    ...Record.values(features).map(([snippet]) => snippet),
                    '',
                    ...Array.dedupe(['IFS', 'OLDPWD', ...Record.keys(at.environment).filter((name) => Scope.identifier.test(name))]),
                ],
                {
                    env: at.environment,
                    extendEnv: false,
                    within: at.timeout,
                },
            ).pipe(
                Effect.flatMap(({ stdout }) =>
                    String.lastIndexOf(stdout, sentinel.text).pipe(
                        Option.map((offset) => stdout.slice(offset + sentinel.text.length)),
                        Effect.fromOption,
                    ),
                ),
                Effect.mapError(ShellError.from({ _tag: 'Host' }, at.shell)),
            );
            const records = Array.chunksOf(printed.split('\0'), 3).filter(Predicate.isTupleOf(3));
            const stated = Array.groupBy(records, ([kind]) => kind);
            const shell = Option.getOrElse(
                Array.findFirst(Struct.keys(shells), (name) => (stated['shell'] ?? []).some(([, held]) => held === name)),
                (): ShellName => 'sh',
            );
            const outputs = new Map((stated['feature'] ?? []).map(([, snippet, output]) => [snippet, output]));
            const measured = Struct.keys(features).filter((feature) => outputs.get(features[feature][0]) === features[feature][1]);
            const plain = new Dialect({ ...Dialect.posix(at.shell, at.environment), variant: shells[shell].variant, features: new Set(measured) });
            const listed = yield* Effect.forEach(records, ([kind, name, value]) => {
                const fallback: readonly Pair[] = name === '' ? [] : [[name, value]];
                return Option.match(name === '' && value !== '' ? Record.get(listings, kind) : Option.none(), {
                    onNone: () => Effect.succeed(fallback),
                    onSome: (listing) => Effect.map(parse(value, plain), (file) => file.stmts.flatMap(({ cmd }) => (cmd?.type === 'CallExpr' ? listing(cmd, plain) : []))),
                });
            });
            const {
                option = [],
                builtin = [],
                alias = [],
                global = [],
                suffix = [],
                variable = [],
                value = [],
            } = Record.map(
                Array.groupBy(Array.zip(records, listed), ([[kind]]) => kind),
                Array.flatMap(([, pairs]) => pairs),
            );
            const values = new Map(value.flatMap(([name, held]) => (held.startsWith('1') ? [[name, held.slice(1)] as const] : [])));
            return new Dialect({
                ...plain,
                options: optionsOf(
                    shell,
                    option.flatMap(([name, state]) => (state === 'on' ? [name] : [])),
                ),
                builtins: new Set(builtin.map(([name]) => name)),
                aliases: new Map([...alias.map(substitution(false)), ...global.map(substitution(true))]),
                suffixes: new Map(suffix),
                variables: new Map([...variable.map(([name]) => name), ...values.keys()].map((name) => [name, Option.fromUndefinedOr(values.get(name))])),
                parameters: new Map(variable.flatMap(([name, kind]) => (kind === '' ? [] : [[name, new Set(kind.split('-'))] as const]))),
            });
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OPTIONS]

const on =
    (name: string): Setting =>
    (set) =>
        set.has(name);
const off = Function.flow(on, Predicate.not);
const options = {
    braceexpand: { zsh: on('braceexpand'), sh: on('braceexpand') },
    braceccl: { zsh: on('braceccl'), sh: Function.constFalse },
    dotglob: { zsh: on('globdots'), sh: on('dotglob') },
    equals: { zsh: on('equals'), sh: Function.constFalse },
    extendedglob: { zsh: on('extendedglob'), sh: Function.constFalse },
    glob: { zsh: on('glob'), sh: off('noglob') },
    globskipdots: { zsh: Function.constTrue, sh: on('globskipdots') },
    globstar: { zsh: Function.constFalse, sh: on('globstar') },
    globsubst: { zsh: on('globsubst'), sh: Function.constTrue },
    ksharrays: { zsh: on('ksharrays'), sh: Function.constTrue },
    multios: { zsh: on('multios'), sh: Function.constFalse },
    nocaseglob: { zsh: off('caseglob'), sh: on('nocaseglob') },
    nomatch: { zsh: on('nomatch'), sh: on('failglob') },
    nounset: { zsh: off('unset'), sh: on('nounset') },
    nullglob: { zsh: Predicate.or(on('nullglob'), on('cshnullglob')), sh: on('nullglob') },
    allexport: { zsh: on('allexport'), sh: on('allexport') },
    lastpipe: { zsh: Function.constTrue, sh: on('lastpipe') },
    aliases: { zsh: on('aliases'), sh: Predicate.or(on('expand_aliases'), on('posix')) },
    octalzeroes: { zsh: on('octalzeroes'), sh: Function.constTrue },
    patsub: { zsh: Function.constFalse, sh: on('patsub_replacement') },
    pipefail: { zsh: on('pipefail'), sh: on('pipefail') },
    posix: { zsh: Function.constFalse, sh: on('posix') },
    wordsplit: { zsh: on('shwordsplit'), sh: Function.constTrue },
    literalBraces: { zsh: off('braceexpand'), sh: Function.constTrue },
    literalRegex: { zsh: Function.constFalse, sh: Function.constTrue },
} as const satisfies Record.ReadonlyRecord<string, Record.ReadonlyRecord<ShellFamily, Setting>>;
const optionsOf = (shell: ShellName, enabled: Iterable<string>): Dialect['options'] => {
    const reported = new Set([...enabled, ...shells[shell].implied]);
    return Record.map(options, (settings) => settings[shells[shell].names](reported));
};

// --- [EXPOSURE]

const quotes: (value: unknown) => readonly DblQuoted[] = Match.type<unknown>().pipe(
    Match.withReturnType<readonly DblQuoted[]>(),
    Match.when(
        (value: unknown): value is DblQuoted => Predicate.hasProperty(value, 'type') && value.type === 'DblQuoted',
        (held) => [held],
    ),
    Match.when(Predicate.isObjectOrArray, (held) => (Array.isArray(held) ? held : Record.values(held)).flatMap(quotes)),
    Match.orElse(() => []),
);
const expose: (part: WordPart, dialect: Dialect) => ReturnType<Dialect['exposed']> = Match.fn((...[part]: Parameters<typeof expose>) => part).pipe(
    Match.withReturnType<ReturnType<Dialect['exposed']>>(),
    Match.when({ type: 'ParamExp' }, (exp, _, dialect) => (dialect.supports('parameterQuotes') ? [] : [exp.exp?.word, exp.repl?.orig, exp.repl?.with].flatMap((word) => word?.parts ?? []).flatMap((inner) => (inner.type === 'DblQuoted' ? [{ quoted: inner, within: exp.type }] : expose(inner, dialect))))),
    Match.when({ type: 'CmdSubst' }, (command, _, dialect) => (dialect.supports('commandQuotes') ? [] : quotes(command.stmts).map((held) => ({ quoted: held, within: command.type })))),
    Match.orElse(() => []),
);

// --- [PROBING]

const substitution =
    (global: boolean) =>
    ([name, substitute]: Pair) =>
        [name, { text: substitute, global }] as const;
const literal = (word: Word | null | undefined, dialect: Dialect) => Option.flatMap(Option.fromNullishOr(word), (held) => Expansion.text(Expansion.expand(held, dialect).expansion));
const listings: Record.ReadonlyRecord<string, (call: CallExpr, dialect: Dialect) => readonly Pair[]> = {
    builtin: ({ args }, dialect) => (Predicate.isTupleOf(2)(args) && Option.contains(literal(args[0], dialect), 'enable') ? Option.toArray(literal(args[1], dialect)).map((name): Pair => [name, '']) : []),
    option: ({ args }, dialect) => (Predicate.isTupleOf(2)(args) ? Option.toArray(Option.all([literal(args[0], dialect), literal(args[1], dialect)])) : []),
    variable: ({ assigns }) => assigns.flatMap(({ name }) => (name === null ? [] : [[name.value, '']])),
    alias: ({ args, assigns }, dialect) => {
        const assigned = assigns.map(({ name, value }) => Option.map(literal(value, dialect), (written): Pair => [name?.value ?? '', written]));
        const spelled = Option.flatMap(literal(args[1], dialect), (pair) =>
            String.indexOf(pair, '=').pipe(
                Option.filter((cut) => cut > 0),
                Option.map((cut): Pair => [pair.slice(0, cut), pair.slice(cut + 1)]),
            ),
        );
        return Option.toArray(Option.firstSomeOf([...assigned, spelled])).filter(([name]) => Scope.identifier.test(name));
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dialect };
