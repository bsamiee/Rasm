import { runProcess } from '@rasm/process/run';
import { Array, Data, type Duration, Effect, Function, Match, Option, Predicate, Record, String, Struct } from 'effect';
import { type ChildProcessSpawner, CommandLine } from 'effect/process';
import { type CallExpr, type CmdSubst, type DblQuoted, type DeclClause, type File, LangVariant, type ParamExp, type Word, type WordPart } from 'sh-syntax';
import { ShellError } from '#/errors';
import { Expansion } from '#/evaluation/expansion';
import { Scope } from '#/evaluation/scope';

// --- [VALUES] --------------------------------------------------------------------------

// --- [PROBE]

const sentinel = '\0shell-probe\n\0';
const features = {
    caseModification: ['x=aB; printf %s "${x^}"', 'AB'],
    sequenceIncrement: ['printf %s {1..5..2}', '135'],
    sequencePadding: ['printf %s {01..02}', '0102'],
    unicode: [globalThis.String.raw`printf %s $'\u0041'`, 'A'],
    nonAsciiUnicode: [globalThis.String.raw`printf %s $'\u0080'`, '\u0080'],
    literalUnicode: [globalThis.String.raw`printf narrow; x=$'\u0080'; [ "$x" = '\u0080' ] || printf %s "$x"`, 'narrow'],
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

// --- [OPTIONS]

const options = {
    aliases: { zsh: ['aliases'], sh: ['expand_aliases', 'posix'] },
    allexport: { zsh: ['allexport'], sh: ['allexport'] },
    braceccl: { zsh: ['braceccl'], sh: [] },
    braceexpand: { zsh: ['braceexpand'], sh: ['braceexpand'] },
    dotglob: { zsh: ['globdots'], sh: ['dotglob'] },
    equals: { zsh: ['equals'], sh: [] },
    errexit: { zsh: ['errexit'], sh: ['errexit'] },
    extendedglob: { zsh: ['extendedglob'], sh: [] },
    glob: { zsh: ['glob'], sh: ['glob'] },
    globskipdots: { zsh: true, sh: ['globskipdots'] },
    globstar: { zsh: [], sh: ['globstar'] },
    globsubst: { zsh: ['globsubst'], sh: true },
    ksharrays: { zsh: ['ksharrays'], sh: true },
    lastpipe: { zsh: true, sh: ['lastpipe'] },
    multios: { zsh: ['multios'], sh: [] },
    nocaseglob: { zsh: ['nocaseglob'], sh: ['nocaseglob'] },
    nocasematch: { zsh: [], sh: ['nocasematch'] },
    nomatch: { zsh: ['nomatch'], sh: ['failglob'] },
    nounset: { zsh: ['nounset'], sh: ['nounset'] },
    nullglob: { zsh: ['nullglob', 'cshnullglob'], sh: ['nullglob'] },
    octalzeroes: { zsh: ['octalzeroes'], sh: true },
    patsub: { zsh: [], sh: ['patsub_replacement'] },
    pipefail: { zsh: ['pipefail'], sh: ['pipefail'] },
    posix: { zsh: [], sh: ['posix'] },
    wordsplit: { zsh: ['shwordsplit'], sh: true },
} as const satisfies Record.ReadonlyRecord<string, Record.ReadonlyRecord<'zsh' | 'sh', true | readonly string[]>>;
const letters: Record.ReadonlyRecord<'zsh' | 'sh', Record.ReadonlyRecord<string, string>> = { zsh: { a: 'allexport', e: 'errexit', F: 'noglob', G: 'nullglob', u: 'nounset', y: 'shwordsplit' }, sh: { a: 'allexport', B: 'braceexpand', e: 'errexit', f: 'noglob', u: 'nounset' } };

// --- [DIALECTS]

const attributes: Record.ReadonlyRecord<string, string> = { a: 'array', A: 'association', i: 'integer', l: 'lower', n: 'nameref', r: 'readonly', t: 'trace', u: 'upper', x: 'export' };
const builtins = [
    ':',
    '.',
    '[',
    'alias',
    'bg',
    'break',
    'builtin',
    'cd',
    'chdir',
    'command',
    'continue',
    'echo',
    'eval',
    'exec',
    'exit',
    'export',
    'false',
    'fc',
    'fg',
    'getopts',
    'hash',
    'jobs',
    'kill',
    'local',
    'popd',
    'print',
    'printf',
    'pushd',
    'pwd',
    'read',
    'readonly',
    'return',
    'set',
    'shift',
    'source',
    'test',
    'times',
    'trap',
    'true',
    'type',
    'typeset',
    'ulimit',
    'umask',
    'unalias',
    'unset',
    'wait',
] as const;
const featuresExcept = (...absent: readonly (keyof typeof features)[]) => new Set(Struct.keys(features)).difference(new Set(absent));
const bash = {
    features: featuresExcept('nonAsciiUnicode', 'parameterQuotes'),
    settings: { braceexpand: true, globskipdots: true, noglob: false, patsub_replacement: true },
    extraBuiltins: ['declare', 'mapfile', 'readarray', 'shopt'],
    shellVariables:
        'BASH BASHOPTS BASHPID BASH_ARGV0 BASH_COMMAND BASH_EXECUTION_STRING BASH_LOADABLES_PATH BASH_MONOSECONDS BASH_SUBSHELL BASH_VERSION COMP_WORDBREAKS EPOCHREALTIME EPOCHSECONDS EUID HISTCMD HOSTNAME HOSTTYPE LINENO MACHTYPE OPTERR OPTIND OSTYPE PATH PPID PS4 RANDOM SECONDS SHELL SHELLOPTS SHLVL SRANDOM TERM UID _'.split(
            ' ',
        ),
    shellArrays: 'BASH_ALIASES BASH_ARGC BASH_ARGV BASH_CMDS BASH_LINENO BASH_SOURCE BASH_VERSINFO DIRSTACK GROUPS'.split(' '),
};
const shells = {
    bash: { ...bash, variant: LangVariant.LangBash },
    bats: { ...bash, variant: LangVariant.LangBats },
    mksh: {
        variant: LangVariant.LangMirBSDKorn,
        features: new Set<keyof typeof features>(['unicode', 'nonAsciiUnicode', 'negativeLength', 'quotedArithmetic', 'commandQuotes', 'parameterQuotes', 'leadingNulls']),
        settings: { braceexpand: true, noglob: false },
        extraBuiltins: [],
        shellVariables: 'BASHPID EPOCHREALTIME KSHEGID KSHGID KSHUID KSH_VERSION LINENO OPTIND PATH PGRP PPID PS1 PS2 PS3 PS4 RANDOM SECONDS SHELL TMOUT USER_ID _'.split(' '),
        shellArrays: ['PIPESTATUS'],
    },
    sh: { variant: LangVariant.LangPOSIX, features: new Set<keyof typeof features>(), settings: { noglob: false, posix: true }, extraBuiltins: [], shellVariables: 'LINENO OPTIND PATH PPID PS1 PS2 PS4'.split(' '), shellArrays: [] },
    zsh: {
        variant: LangVariant.LangZsh,
        features: featuresExcept('caseModification', 'literalUnicode', 'parameterTransformation'),
        settings: { aliases: true, braceexpand: true, equals: true, glob: true, multios: true, nomatch: true },
        extraBuiltins: ['declare', 'setopt', 'unsetopt'],
        shellVariables:
            'ARGC CDPATH COLUMNS CPUTYPE EGID EUID FIGNORE FPATH FUNCNEST GID HISTCHARS HISTCMD HISTSIZE HOME HOST KEYTIMEOUT LINENO LINES LISTMAX LOGNAME MACHTYPE MAILCHECK MAILPATH MANPATH MODULE_PATH NULLCMD OPTARG OPTIND OSTYPE PATH PPID PROMPT PROMPT2 PROMPT3 PROMPT4 PS1 PS2 PS3 PS4 PSVAR RANDOM READNULLCMD SAVEHIST SECONDS SHLVL SPROMPT TERM TIMEFMT TMPPREFIX TRY_BLOCK_ERROR TRY_BLOCK_INTERRUPT TTY TTYIDLE UID USERNAME VENDOR WATCH WORDCHARS ZSH_ARGZERO ZSH_EVAL_CONTEXT ZSH_EXECUTION_STRING ZSH_NAME ZSH_PATCHLEVEL ZSH_SUBSHELL ZSH_VERSION _ histchars prompt status'.split(
                ' ',
            ),
        shellArrays:
            'aliases argv builtins cdpath commands dirstack fignore fpath funcfiletrace funcsourcetrace funcstack functions functrace galiases history historywords jobdirs jobstates jobtexts keymaps mailpath manpath module_path modules nameddirs options parameters patchars path pipestatus psvar reswords saliases signals termcap terminfo userdirs usergroups watch widgets zsh_eval_context'.split(
                ' ',
            ),
    },
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Request = { readonly binary: string; readonly environment: Record.ReadonlyRecord<string, string>; readonly cwd?: string; readonly startupFile?: string; readonly timeout?: Duration.Input };
type Row = readonly [name: string, value: string];

class Dialect extends Data.Class<{
    readonly binary: string;
    readonly variant: LangVariant;
    readonly environment: Record.ReadonlyRecord<string, string>;
    readonly features: ReadonlySet<keyof typeof features>;
    readonly settings: ReadonlyMap<string, boolean>;
    readonly builtins: ReadonlySet<string>;
    readonly aliases: ReadonlyMap<string, { readonly text: string; readonly global: boolean }>;
    readonly suffixAliases: ReadonlyMap<string, string>;
    readonly variables: ReadonlyMap<string, { readonly value: Option.Option<string>; readonly attributes: ReadonlySet<string> }>;
    readonly hasAllVariables: boolean;
}> {
    static of(shell: keyof typeof shells, { binary = shell, environment }: { readonly binary?: string; readonly environment?: Record.ReadonlyRecord<string, string> } = {}): Dialect {
        const { variant, settings, extraBuiltins, shellVariables, shellArrays, ...spoken } = shells[shell];
        const variable = (name: string, value: Option.Option<string>, ...traits: readonly string[]) => [name, { value, attributes: new Set(traits) }] as const;
        const unread = environment === undefined ? [] : [...shellVariables.map((name) => variable(name, Option.none())), ...shellArrays.map((name) => variable(name, Option.none(), 'array'))];
        const variables = [...unread, ...Record.toEntries(environment ?? {}).map(([name, value]) => variable(name, Option.some(value), 'export'))];
        return new Dialect({ ...spoken, variant, binary, environment: environment ?? {}, settings: new Map(Object.entries(settings)), builtins: new Set([...builtins, ...extraBuiltins]), aliases: new Map(), suffixAliases: new Map(), variables: new Map(variables), hasAllVariables: environment !== undefined });
    }

    static readonly probe = (parse: (source: string, dialect: Dialect) => Effect.Effect<File, ShellError>) =>
        Effect.fnUntraced(function* (request: Request): Effect.fn.Return<Dialect, ShellError, ChildProcessSpawner.ChildProcessSpawner> {
            const { binary, environment } = request;
            const records = Array.chunksOf((yield* ask(request)).split('\0'), 3).filter(Predicate.isTupleOf(3));
            const reported = Map.groupBy(records, ([kind]) => kind);
            const rows = (kind: string): Row[] => reported.get(kind)?.flatMap(([, name, value]): Row[] => (name === '' ? [] : [[name, value]])) ?? [];
            const family = reported.get('shell')?.[0]?.[1];
            const shell = Struct.keys(shells).find((name) => name === family) ?? 'sh';
            const answers = new Map(rows('feature'));
            const baseDialect = new Dialect({ ...Dialect.of(shell, { binary, environment }), features: new Set(Struct.keys(features).filter((feature) => answers.get(feature) === features[feature][1])) });
            const reading = { role: 'Argument', split: Option.none, secret: Function.constFalse, scope: Scope.start({ dialect: baseDialect }) } as const;
            const { alias, exported, readonly, variable } = yield* Effect.all(
                Record.map(listings, (collect, kind) => {
                    const source = reported.get(kind)?.find(([, name]) => name === '')?.[2] ?? '';
                    return source === '' ? Effect.succeed(rows(kind)) : Effect.map(parse(source, baseDialect), ({ stmts }) => stmts.flatMap(({ cmd }) => (cmd?.type === 'CallExpr' || cmd?.type === 'DeclClause' ? collect(cmd, (word) => Expansion.of(word, reading).text) : [])));
                }),
            );
            const aliases = (entries: readonly Row[], global: boolean) => entries.map(([name, text]) => [name, { text, global }] as const);
            const traits = Map.groupBy(
                [
                    ...variable.map(([name, traitText]) => ({ name, attributes: shell === 'zsh' ? traitText.split('-') : Array.getSomes([...traitText].map((letter) => Record.get(attributes, letter))) })),
                    ...[...exported.map(([name]) => name), ...Record.keys(environment)].map((name) => ({ name, attributes: ['export'] })),
                    ...readonly.map(([name]) => ({ name, attributes: ['readonly'] })),
                ],
                ({ name }) => name,
            );
            const values = new Map(rows('value').flatMap(([name, reply]) => (reply.startsWith('1') ? [[name, Option.liftPredicate(reply.slice(1), (text) => name === 'IFS' || environment[name] === text)] as const] : [])));
            return new Dialect({
                ...baseDialect,
                settings: new Map([...(shell === 'sh' ? baseDialect.settings : []), ...rows('option').map(([name, state]) => [name, state === 'on'] as const)]),
                builtins: new Set(rows('builtin').map(([name]) => name)),
                aliases: new Map([...aliases(alias, false), ...aliases(rows('global'), true)]),
                suffixAliases: new Map(rows('suffix')),
                variables: new Map([...variable.map(([name]) => name), ...values.keys()].map((name) => [name, { value: values.get(name) ?? Option.none(), attributes: new Set(traits.get(name)?.flatMap(Struct.get('attributes'))) }])),
            });
        });

    // --- [LANGUAGE]

    get isZsh(): boolean {
        return this.variant === LangVariant.LangZsh;
    }

    get isBash(): boolean {
        return this.variant === LangVariant.LangBash || this.variant === LangVariant.LangBats;
    }

    get isPosix(): boolean {
        return this.variant === LangVariant.LangPOSIX;
    }

    supports(feature: keyof typeof features): boolean {
        return this.features.has(feature);
    }

    // --- [OPTIONS]

    static switches(words: readonly string[]): readonly Parameters<Dialect['configure']>[0][] {
        const flags = /^[+\-][A-Za-z]/v;
        return Array.takeWhile(words, (word, index) => flags.test(word) || /^[+\-][A-Za-z]*o$/v.test(words[index - 1] ?? '')).map((word, index) =>
            flags.test(word)
                ? Array.fromIterable(word.slice(1))
                      .filter((letter) => letter !== 'o')
                      .map((letter) => [letter, word.startsWith('-')] as const)
                : [[word, words[index - 1]?.startsWith('-') === true] as const],
        );
    }

    readonly options: Record.ReadonlyRecord<keyof typeof options, boolean> = Record.map(options, (optionNames) => {
        const names: true | readonly string[] = optionNames[this.isZsh ? 'zsh' : 'sh'];
        return names === true || names.some((name) => this.settings.get(name) ?? this.settings.get(name.startsWith('no') ? name.slice(2) : `no${name}`) === false);
    });

    configure(changes: readonly (readonly [name: string, on: boolean])[]): Dialect {
        const changed = changes.map(([option, on]) => {
            const optionName = Option.getOrElse(Record.get(letters[this.isZsh ? 'zsh' : 'sh'], option), () => (this.isZsh ? option.toLowerCase().replaceAll('_', '') : option));
            const isNegated = this.isZsh && optionName.startsWith('no') && !this.settings.has(optionName);
            return [isNegated ? optionName.slice(2) : optionName, on !== isNegated] as const;
        });
        return new Dialect({ ...this, settings: new Map([...this.settings, ...changed]) });
    }

    // --- [WORDS]

    quotesExpandingBraces(parts: readonly WordPart[]): readonly { readonly quoted: DblQuoted; readonly parent: (CmdSubst | ParamExp)['type'] }[] {
        return this.options.braceexpand && (!this.supports('parameterQuotes') || !this.supports('commandQuotes')) ? parts.flatMap((part) => (part.type === 'DblQuoted' ? part.parts.flatMap((inner) => expose(inner, this)) : [])) : [];
    }

    expandAlias(name: string, isCommand: boolean): Option.Option<string> {
        const direct = Option.filter(Option.fromUndefinedOr(this.aliases.get(name)), ({ global }) => global || isCommand);
        const program = isCommand && name.includes('.') ? Option.fromUndefinedOr(this.suffixAliases.get(name.slice(name.lastIndexOf('.') + 1))) : Option.none();
        const expansion = Option.orElse(Option.map(direct, Struct.get('text')), () => Option.map(program, (opened) => `${opened} ${name}`));
        return this.options.aliases ? expansion : Option.none();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [QUOTING]

const quotes: (value: unknown) => readonly DblQuoted[] = Match.type<unknown>().pipe(
    Match.withReturnType<readonly DblQuoted[]>(),
    Match.when(
        (value: unknown): value is DblQuoted => Predicate.hasProperty(value, 'type') && value.type === 'DblQuoted',
        (quoted) => [quoted],
    ),
    Match.when(Predicate.isObjectOrArray, (value) => (Array.isArray(value) ? value : Record.values(value)).flatMap(quotes)),
    Match.orElse(() => []),
);
const expose = (part: WordPart, dialect: Dialect): ReturnType<Dialect['quotesExpandingBraces']> => {
    const words = part.type === 'ParamExp' && !dialect.supports('parameterQuotes') ? [part.exp?.word, part.repl?.orig, part.repl?.with] : [];
    const commands = part.type === 'CmdSubst' && !dialect.supports('commandQuotes') ? quotes(part.stmts) : [];
    return [...words.flatMap((word) => word?.parts ?? []).flatMap((inner) => (inner.type === 'DblQuoted' ? [{ quoted: inner, parent: 'ParamExp' as const }] : expose(inner, dialect))), ...commands.map((quoted) => ({ quoted, parent: 'CmdSubst' as const }))];
};

// --- [PROBING]

const ask = Effect.fnUntraced(
    function* ({ binary, environment, cwd, startupFile, timeout }: Request) {
        const startup = yield* Effect.fromResult(CommandLine.join(startupFile === undefined ? [] : ['.', startupFile]));
        const argumentsLine = yield* Effect.fromResult(CommandLine.join(['set', '--', ...Record.toEntries(features).flatMap(([name, [snippet]]) => [name, snippet]), '', ...Array.dedupe(['IFS', 'OLDPWD', ...Record.keys(environment).filter((name) => Scope.identifier.test(name))])]));
        const { stdout } = yield* runProcess(
            [
                binary,
                '-c',
                `${startup}
${argumentsLine}
printf '${sentinel.replaceAll('\0', globalThis.String.raw`\0`)}'
printf 'shell\\0%s\\0\\0' "\${ZSH_VERSION:+zsh}\${BASH_VERSION:+bash}\${KSH_VERSION:+mksh}"
while [ -n "$1" ]; do printf 'feature\\0%s\\0%s\\0' "$1" "$( { eval "$2"; } 2>/dev/null )"; shift 2; done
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
*) case \${BASH_VERSION:+b} in
b) builtin enable | while IFS=' \t' read -r _ b; do printf 'builtin\\0%s\\0\\0' "$b"; done ;;
*) for b in ${builtins.join(' ')}; do case $(unalias "$b" 2>/dev/null; unset -f "$b" 2>/dev/null; command -v -- "$b" 2>/dev/null) in */*|'') ;; *) printf 'builtin\\0%s\\0\\0' "$b" ;; esac; done ;;
esac
{ set -o; shopt; } 2>/dev/null | while IFS=' \t' read -r o s _; do printf 'option\\0%s\\0%s\\0' "$o" "$s"; done
printf 'variable\\0\\0'; declare -p 2>/dev/null || set
printf '\\0exported\\0\\0'; export -p; printf '\\0readonly\\0\\0'; readonly -p; printf '\\0alias\\0\\0'; alias; printf '\\0'
while [ "$#" -gt 0 ]; do eval "printf 'value\\\\0%s\\\\0%s\\\\0' \\"\\$1\\" \\"\\\${$1+1}\\\${$1-}\\""; shift; done ;;
esac`,
                binary,
            ],
            { cwd, env: environment, extendEnv: false, timeout },
        );
        const offset = yield* Effect.fromOption(String.lastIndexOf(stdout, sentinel));
        return stdout.slice(offset + sentinel.length);
    },
    (effect, { binary }) => Effect.mapError(effect, ShellError.from({ _tag: 'Unavailable' }, binary)),
);

// --- [DECLARATIONS]

const declaredNames = ({ args }: CallExpr | DeclClause, read: (word: Word) => Option.Option<string>): readonly Row[] => args.flatMap((arg) => (arg.type === 'Assign' ? Array.fromNullishOr(arg.name?.value) : Option.toArray(read(arg)).flatMap((text) => /^[A-Z_a-z]\w*(?==)/v.exec(text) ?? []))).map((name) => [name, '']);
const listings = {
    variable: (call, read) => {
        const assigns = call.type === 'DeclClause' ? call.args : call.assigns;
        const flags = assigns.flatMap(({ name, value }) => (name === null && value !== null ? Option.toArray(read(value)) : []));
        return assigns.flatMap(({ name, naked, array }): readonly Row[] => (name === null || naked ? [] : [[name.value, `${flags.join('')}${array === null ? '' : 'a'}`]]));
    },
    exported: declaredNames,
    readonly: declaredNames,
    alias: ({ args, assigns }, read) => {
        const assigned = assigns.flatMap(({ name, value }) => (name === null || value === null ? [] : Option.toArray(Option.map(read(value), (text): Row => [name.value, text]))));
        const pairs = args
            .slice(-1)
            .flatMap((word) => (word.type === 'Word' ? Option.toArray(read(word)) : []))
            .flatMap((pair): readonly Row[] => {
                const separator = pair.indexOf('=');
                return separator > 0 ? [[pair.slice(0, separator), pair.slice(separator + 1)]] : [];
            });
        return [...assigned, ...pairs].slice(0, 1);
    },
} satisfies Record.ReadonlyRecord<string, (call: CallExpr | DeclClause, read: (word: Word) => Option.Option<string>) => readonly Row[]>;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dialect };
