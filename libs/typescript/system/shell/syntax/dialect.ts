import { run } from '@rasm/process/child/run';
import { Array, Data, type Duration, Effect, Function, Match, Option, Predicate, Record, String, Struct } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import { type CallExpr, type CmdSubst, type DblQuoted, type DeclClause, type File, LangVariant, type ParamExp, type Word, type WordPart } from 'sh-syntax';
import { ShellError } from '#/errors';
import { Expansion } from '#/evaluation/expansion';
import { Scope } from '#/evaluation/scope';

// --- [VALUES] --------------------------------------------------------------------------

const sentinel = { format: globalThis.String.raw`\0shell-probe\n\0`, text: '\0shell-probe\n\0' } as const;
const features = {
    caseModification: ['x=aB; printf %s "${x^}"', 'AB'],
    sequenceIncrement: ['printf %s {1..5..2}', '135'],
    sequencePadding: ['printf %s {01..02}', '0102'],
    unicode: [globalThis.String.raw`printf %s $'\u0041'`, 'A'],
    wide: [globalThis.String.raw`printf %s $'\u0080'`, '\u0080'],
    narrow: [globalThis.String.raw`printf narrow; x=$'\u0080'; [ "$x" = '\u0080' ] || printf %s "$x"`, 'narrow'],
    negativeLength: ['x=abc; printf %s "${x:0:-1}"', 'ab'],
    parameterTransformation: ['x=a; printf %s "${x@Q}"', "'a'"],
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
} as const satisfies Record.ReadonlyRecord<string, readonly [snippet: string, output: string]>;
const posix: ReadonlyMap<string, boolean> = new Map([['posix', true]]);
const variants = { zsh: LangVariant.LangZsh, bash: LangVariant.LangBash, sh: LangVariant.LangPOSIX };

// --- [TYPES] ---------------------------------------------------------------------------

type Setting = Predicate.Predicate<ReadonlyMap<string, boolean>>;
type Row = readonly [name: string, value: string];
type Request = { readonly shell: string; readonly environment: Record.ReadonlyRecord<string, string>; readonly source?: string; readonly timeout?: Duration.Input };

class Dialect extends Data.Class<{
    readonly binary: string;
    readonly variant: LangVariant;
    readonly environment: Record.ReadonlyRecord<string, string>;
    readonly features: ReadonlySet<keyof typeof features>;
    readonly settings: ReadonlyMap<string, boolean>;
    readonly options: Record.ReadonlyRecord<keyof typeof options, boolean>;
    readonly builtins: ReadonlySet<string>;
    readonly aliases: ReadonlyMap<string, { readonly text: string; readonly global: boolean }>;
    readonly suffixes: ReadonlyMap<string, string>;
    readonly variables: ReadonlyMap<string, { readonly value: Option.Option<string>; readonly exported: boolean; readonly list: boolean }>;
}> {
    static posix(binary: string, environment: Record.ReadonlyRecord<string, string>): Dialect {
        return new Dialect({ binary, variant: LangVariant.LangPOSIX, environment, features: new Set(), settings: posix, options: optionsOf(LangVariant.LangPOSIX, posix), builtins: new Set(), aliases: new Map(), suffixes: new Map(), variables: new Map() });
    }

    static readonly probe = (parse: (source: string, dialect: Dialect) => Effect.Effect<File, ShellError>) =>
        Effect.fnUntraced(function* (at: Request): Effect.fn.Return<Dialect, ShellError, ChildProcessSpawner.ChildProcessSpawner> {
            const printed = yield* ask(at);
            const records = Array.chunksOf(printed.split('\0'), 3).filter(Predicate.isTupleOf(3));
            const stated = new Map(records.map(([kind, name, value]) => [kind === 'feature' ? name : kind, kind === 'feature' ? value : name]));
            const shell = Option.getOrElse(
                Array.findFirst(Struct.keys(variants), (name) => name === stated.get('shell')),
                () => 'sh' as const,
            );
            const plain = new Dialect({ ...Dialect.posix(at.shell, at.environment), variant: variants[shell], features: new Set(Struct.keys(features).filter((feature) => stated.get(features[feature][0]) === features[feature][1])) });
            const listed = yield* Effect.forEach(records, ([kind, name, value]) => {
                const listing = name === '' && value !== '' ? Record.get(listings, kind) : Option.none();
                const row: readonly Row[] = name === '' ? [] : [[name, value]];
                return Option.match(listing, {
                    onNone: () => Effect.succeed(row),
                    onSome: (read) =>
                        Effect.map(parse(value, plain), ({ stmts }) =>
                            stmts.flatMap(({ cmd }) => (cmd?.type === 'CallExpr' || cmd?.type === 'DeclClause' ? read(cmd, (word) => Expansion.of(word, { role: 'Argument', split: Option.none, secret: Function.constFalse, programs: new Map(), scope: Scope.start({ dialect: plain }) }).text) : [])),
                        ),
                });
            });
            const rows = Record.map(
                Array.groupBy(Array.zip(records, listed), ([[kind]]) => kind),
                Array.flatMap(([, held]) => held),
            );
            const { option = [], builtin = [], alias = [], global = [], suffix = [], variable = [], exported = [], value = [] } = rows;
            const kinds = new Map(variable);
            const settings = new Map([...option.map(([name, state]) => [name, state === 'on'] as const), ...(shell === 'sh' ? posix : [])]);
            const names = new Set([...exported.map(([name]) => name), ...Record.keys(at.environment)]);
            const values = new Map(value.flatMap(([name, held]) => (held.startsWith('1') ? [[name, held.slice(1)] as const] : [])));
            return new Dialect({
                ...plain,
                settings,
                options: optionsOf(plain.variant, settings),
                builtins: new Set(builtin.map(([name]) => name)),
                aliases: new Map([...alias.map((row) => [row, false] as const), ...global.map((row) => [row, true] as const)].map(([[name, text], isGlobal]) => [name, { text, global: isGlobal }])),
                suffixes: new Map(suffix),
                variables: new Map([...kinds.keys(), ...values.keys()].map((name) => [name, { value: Option.fromUndefinedOr(values.get(name)), exported: names.has(name) || /export/v.test(kinds.get(name) ?? ''), list: /array|association/v.test(kinds.get(name) ?? '') }])),
            });
        });

    get isZsh(): boolean {
        return this.variant === LangVariant.LangZsh;
    }

    configure(changes: readonly (readonly [name: string, on: boolean])[]): Dialect {
        const settings = new Map([
            ...this.settings,
            ...changes.map(([given, on]) => {
                const spelled = Option.getOrElse(Record.get(letters[this.isZsh ? 'zsh' : 'sh'], given), () => (this.isZsh ? given.toLowerCase().replaceAll('_', '') : given));
                const isNegated = this.isZsh && spelled.startsWith('no') && !this.settings.has(spelled);
                return [isNegated ? spelled.slice(2) : spelled, on !== isNegated] as const;
            }),
        ]);
        return new Dialect({ ...this, settings, options: optionsOf(this.variant, settings) });
    }

    supports(feature: keyof typeof features): boolean {
        return this.features.has(feature);
    }

    quotesExpandingBraces(parts: readonly WordPart[]): readonly { readonly quoted: DblQuoted; readonly parent: (CmdSubst | ParamExp)['type'] }[] {
        return this.options.braceexpand && (!this.supports('parameterQuotes') || !this.supports('commandQuotes')) ? parts.flatMap((part) => (part.type === 'DblQuoted' ? part.parts.flatMap((inner) => expose(inner, this)) : [])) : [];
    }

    alias(name: string, command: boolean): Option.Option<string> {
        const direct = Option.map(
            Option.filter(Option.fromUndefinedOr(this.aliases.get(name)), ({ global }) => global || command),
            Struct.get('text'),
        );
        const suffixed = () =>
            (command ? String.lastIndexOf(name, '.') : Option.none()).pipe(
                Option.flatMapNullishOr((dot) => this.suffixes.get(name.slice(dot + 1))),
                Option.map((program) => `${program} ${name}`),
            );
        return this.options.aliases ? Option.orElse(direct, suffixed) : Option.none();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OPTIONS]

const on =
    (name: string): Setting =>
    (settings) =>
        settings.get(name) === true;
const off = Function.flow(on, Predicate.not);
const options = {
    braceexpand: { zsh: on('braceexpand'), sh: on('braceexpand') },
    braceccl: { zsh: on('braceccl'), sh: Function.constFalse },
    dotglob: { zsh: on('globdots'), sh: on('dotglob') },
    equals: { zsh: on('equals'), sh: Function.constFalse },
    errexit: { zsh: on('errexit'), sh: on('errexit') },
    extendedglob: { zsh: on('extendedglob'), sh: Function.constFalse },
    glob: { zsh: on('glob'), sh: off('noglob') },
    globskipdots: { zsh: Function.constTrue, sh: on('globskipdots') },
    globstar: { zsh: Function.constFalse, sh: on('globstar') },
    globsubst: { zsh: on('globsubst'), sh: Function.constTrue },
    ksharrays: { zsh: on('ksharrays'), sh: Function.constTrue },
    multios: { zsh: on('multios'), sh: Function.constFalse },
    nocaseglob: { zsh: off('caseglob'), sh: on('nocaseglob') },
    nocasematch: { zsh: Function.constFalse, sh: on('nocasematch') },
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
} as const satisfies Record.ReadonlyRecord<string, Record.ReadonlyRecord<'zsh' | 'sh', Setting>>;
const optionsOf = (variant: LangVariant, settings: Dialect['settings']): Dialect['options'] => Record.map(options, ({ zsh, sh }) => (variant === LangVariant.LangZsh ? zsh : sh)(settings));
const letters: Record.ReadonlyRecord<'zsh' | 'sh', Record.ReadonlyRecord<string, string>> = { zsh: { a: 'allexport', e: 'errexit', F: 'noglob', G: 'nullglob', u: 'nounset', y: 'shwordsplit' }, sh: { a: 'allexport', B: 'braceexpand', e: 'errexit', f: 'noglob', u: 'nounset' } };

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
const expose = (part: WordPart, dialect: Dialect): ReturnType<Dialect['quotesExpandingBraces']> => {
    const words = part.type === 'ParamExp' && !dialect.supports('parameterQuotes') ? [part.exp?.word, part.repl?.orig, part.repl?.with] : [];
    const commands = part.type === 'CmdSubst' && !dialect.supports('commandQuotes') ? quotes(part.stmts) : [];
    return [...words.flatMap((word) => word?.parts ?? []).flatMap((inner) => (inner.type === 'DblQuoted' ? [{ quoted: inner, parent: 'ParamExp' as const }] : expose(inner, dialect))), ...commands.map((quoted) => ({ quoted, parent: 'CmdSubst' as const }))];
};

// --- [PROBING]

const ask = (at: Request) =>
    run(
        [
            at.shell,
            '-c',
            `[ -z "$1" ] || . "$1"
printf "$2"
shift 2
printf 'shell\\0%s\\0\\0' "\${ZSH_VERSION:+zsh}\${BASH_VERSION:+bash}"
while [ -n "$1" ]; do printf 'feature\\0%s\\0%s\\0' "$1" "$( { eval "$1"; } 2>/dev/null )"; shift; done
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
printf 'option\\0\\0'; { set -o; shopt; } 2>/dev/null; printf '\\0variable\\0\\0'; set; printf '\\0exported\\0\\0'; export -p; printf '\\0alias\\0\\0'; alias; printf '\\0'
while [ "$#" -gt 0 ]; do eval "printf 'value\\\\0%s\\\\0%s\\\\0' \\"\\$1\\" \\"\\\${$1+1}\\\${$1-}\\""; shift; done ;;
esac`,
            at.shell,
            at.source ?? '',
            sentinel.format,
            ...Record.values(features).map(([snippet]) => snippet),
            '',
            ...Array.dedupe(['IFS', 'OLDPWD', ...Record.keys(at.environment).filter((name) => Scope.identifier.test(name))]),
        ],
        { env: at.environment, extendEnv: false, within: at.timeout },
    ).pipe(
        Effect.flatMap(({ stdout }) =>
            String.lastIndexOf(stdout, sentinel.text).pipe(
                Option.map((offset) => stdout.slice(offset + sentinel.text.length)),
                Effect.fromOption,
            ),
        ),
        Effect.mapError(ShellError.from({ _tag: 'Unavailable' }, at.shell)),
    );
const listings: Record.ReadonlyRecord<string, (call: CallExpr | DeclClause, read: (word: Word) => Option.Option<string>) => readonly Row[]> = {
    builtin: ({ args: [head, name] }, read) =>
        head?.type === 'Word' && name?.type === 'Word' && Option.contains(read(head), 'enable')
            ? read(name).pipe(
                  Option.map((held): Row => [held, '']),
                  Option.toArray,
              )
            : [],
    option: ({ args: [name, state] }, read) => (name?.type === 'Word' && state?.type === 'Word' ? Option.toArray(Option.all([read(name), read(state)])) : []),
    variable: ({ assigns }) => assigns.flatMap(({ name, array }): readonly Row[] => (name === null ? [] : [[name.value, array === null ? '' : 'array']])),
    exported: ({ args }, read) =>
        args.flatMap((arg): readonly Row[] =>
            (arg.type === 'Assign'
                ? Array.fromNullishOr(arg.name?.value)
                : Option.toArray(read(arg))
                      .filter((text) => Scope.assignment.test(text))
                      .map((text) => text.slice(0, text.indexOf('=')))
            ).map((name) => [name, '']),
        ),
    alias: ({ args, assigns }, read) => {
        const assigned = assigns.flatMap(({ name, value }) =>
            name === null || value === null
                ? []
                : read(value).pipe(
                      Option.map((text): Row => [name.value, text]),
                      Option.toArray,
                  ),
        );
        const spelled = args
            .slice(-1)
            .flatMap((word) => (word.type === 'Word' ? Option.toArray(read(word)) : []))
            .flatMap((pair): readonly Row[] => [[pair.slice(0, Math.max(pair.indexOf('='), 0)), pair.slice(pair.indexOf('=') + 1)]]);
        return [...assigned, ...spelled].slice(0, 1).filter(([name]) => Scope.identifier.test(name));
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dialect };
