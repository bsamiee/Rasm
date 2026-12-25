import { Array, Data, Number, Option, String, Struct } from 'effect';
import { CommandWord } from '#/analysis/command-word';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import { Usage } from '#/programs/usage';

// --- [VALUES] --------------------------------------------------------------------------

const arities = { none: { attached: 0, total: 0 }, optional: { attached: 1, total: 0 }, one: { attached: 1, total: 1 }, rest: { attached: 1, total: Infinity } } as const;
const counts = { one: { minimum: 1, maximum: 1 }, optional: { minimum: 0, maximum: 1 }, rest: { minimum: 0, maximum: Infinity } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type UsageArgument = Usage['arguments'][number];
type UsageFlag = Usage['flags'][number];
type Bound = { readonly argument: UsageArgument; readonly words: readonly CommandWord[] };
type Occurrence = { readonly spelling: string; readonly attached: Option.Option<CommandWord> };
type Reading = Pick<Arguments, 'subcommands' | 'flags' | 'ambiguous'> & { readonly usage: Usage; readonly operands: readonly CommandWord[]; readonly dashed: Option.Option<number>; readonly isEnded: boolean; readonly next: number };
type Source = { readonly from: Data.TaggedEnum<{ Text: { readonly text: Option.Option<string> }; File: { readonly path: Field }; Input: object }>; readonly isShell: boolean; readonly zero: Option.Option<CommandWord>; readonly operands: readonly CommandWord[] };

class FlagBinding extends Data.Class<{ readonly spellings: UsageFlag['spellings']; readonly spelling: string; readonly spelled: CommandWord; readonly values: readonly CommandWord[]; readonly argument: Option.Option<UsageArgument>; readonly depth: number }> {
    spells(...names: readonly string[]): boolean {
        return this.spellings.some((spelling) => names.includes(spelling));
    }
}

class Arguments extends Data.Class<{
    readonly usage: Option.Option<Usage>;
    readonly subcommands: readonly CommandWord[];
    readonly flags: readonly FlagBinding[];
    readonly positional: readonly Bound[];
    readonly extras: readonly CommandWord[];
    readonly rest: readonly CommandWord[];
    readonly ambiguous: boolean;
    readonly cwd: Field;
}> {
    static parse(usage: Option.Option<Usage>, words: readonly CommandWord[], cwd: Field): Arguments {
        const start: Reading = { usage: Option.getOrElse(usage, () => Usage.blank), subcommands: [], flags: [], operands: [], dashed: Option.none(), isEnded: false, ambiguous: false, next: 1 };
        const { operands, dashed, ...read } = words.reduce(bind, start);
        const declared = Option.getOrElse(read.usage.operands, () => []).filter(meets(read.flags));
        const suffixes = Array.scanRight(declared, 0, (total, { count }) => total + counts[count].minimum);
        const [consumed, positional] = Array.mapAccum(declared, 0, (from, argument, at) => {
            const size = Number.clamp(operands.length - from - (suffixes[at + 1] ?? 0), counts[argument.count]);
            const candidates = operands.slice(from, from + size);
            const accepted = argument.roles.includes('assignment') ? Array.takeWhile(candidates, ({ text }) => Option.exists(text, (written) => Scope.assignment.test(written))) : candidates;
            return [from + accepted.length, { argument, words: accepted }];
        });
        return new Arguments({ ...Struct.pick(read, ['subcommands', 'flags', 'ambiguous']), usage: Option.as(usage, read.usage), positional, extras: operands.slice(consumed), rest: Option.match(dashed, { onNone: () => [], onSome: (at) => operands.slice(at) }), cwd });
    }

    // --- [WORDS]

    readonly #bound: readonly Bound[] = [...this.positional, ...this.flags.flatMap(({ argument, values }) => Option.toArray(argument).map((declared) => ({ argument: declared, words: values })))];

    get operands(): readonly { readonly word: CommandWord; readonly roles: UsageArgument['roles'] }[] {
        return [...this.positional.flatMap(({ argument, words }) => words.map((word) => ({ word, roles: argument.roles }))), ...this.extras.map((word) => ({ word, roles: [] }))];
    }

    get input(): Option.Option<UsageArgument> {
        const isFed = this.operands.some(({ word, roles }) => (roles.includes('read') && !word.spells('-')) || roles.includes('script') || roles.includes('shell'));
        return isFed ? Option.none() : this.#stream('input');
    }

    get output(): Option.Option<UsageArgument> {
        return this.#stream('output');
    }

    #stream(side: 'input' | 'output'): Option.Option<UsageArgument> {
        return Option.filter(Option.flatMap(this.usage, Struct.get(side)), meets(this.flags));
    }

    collect(...roles: UsageArgument['roles']): readonly { readonly argument: UsageArgument; readonly words: Array.NonEmptyReadonlyArray<CommandWord> }[] {
        return this.#bound.flatMap(({ argument, words }) => (Array.isReadonlyArrayNonEmpty(words) && argument.roles.some((role) => roles.includes(role)) ? [{ argument, words }] : []));
    }

    #follow(argument: UsageArgument): readonly CommandWord[] {
        const at = this.positional.findIndex((bound) => bound.argument === argument);
        return at === -1 ? [] : [...this.positional.slice(at + 1).flatMap(({ words }) => words), ...this.extras];
    }

    // --- [EFFECTS]

    get reads(): readonly Field[] {
        return this.#paths('read', 'execute');
    }

    get writes(): readonly Field[] {
        return this.#paths('write', 'create');
    }

    get deletes(): readonly Field[] {
        return this.#paths('delete');
    }

    #paths(...roles: UsageArgument['roles']): readonly Field[] {
        return this.collect(...roles).flatMap(({ argument, words }) =>
            words.flatMap(({ field }) => {
                const path = field.resolve(this.cwd);
                return [path, ...(argument.tree ? Option.toArray(path.subtree) : [])];
            }),
        );
    }

    get host(): Option.Option<CommandWord> {
        return Option.map(Array.head(this.collect('host')), ({ words: [host] }) => host);
    }

    get isolated(): boolean {
        return this.#bound.some(({ argument, words }) => argument.roles.includes('unset') && words.length === 0);
    }

    get environment(): readonly (readonly [name: string, value: Parameter])[] {
        const unset = this.collect('unset').flatMap(({ words }) => words.flatMap(({ text }) => Option.toArray(text)));
        const assigned = Array.getSomes(this.collect('assignment').flatMap(({ words }) => words.map((word) => word.split())));
        return [...unset.map((name) => [name, Parameter.unset] as const), ...assigned.flatMap(({ name, value }) => Option.toArray(value).map((parameter) => [name, parameter] as const))];
    }

    // --- [CODE]

    get opaque(): boolean {
        return Option.isNone(this.usage) || this.ambiguous || this.collect('code').length > 0 || Option.exists(this.input, ({ roles }) => roles.includes('command') || roles.includes('code'));
    }

    get code(): readonly CommandWord[] {
        return this.collect('shell', 'script', 'code', 'variable').flatMap(({ words }) => words);
    }

    get commands(): readonly (readonly CommandWord[])[] {
        const tokens = this.#bound.filter(({ argument }) => argument.roles.includes('placeholder')).flatMap(({ argument, words }) => [...patternsOf(argument), ...words.flatMap(({ text }) => Option.toArray(Option.filter(text, String.isNonEmpty)).map(RegExp.escape))]);
        const input = Origin.Input();
        return this.collect('command').map(({ argument, words }) => {
            const sources = [...patternsOf(argument), ...tokens];
            const pattern = new RegExp(sources.length === 0 ? '(?!)' : sources.map((source) => `(?:${source})`).join('|'), 'gu');
            const filled = words.map((word) => {
                const { field, isFed } = Option.match(word.text, { onNone: () => word.field, onSome: Field.known }).fill(pattern, input);
                return { word: new CommandWord({ ...word, field }), isFed };
            });
            return [...filled.map(Struct.get('word')), ...(argument.appends && !filled.some(Struct.get('isFed')) ? [CommandWord.inexact(Field.unknown(input))] : [])];
        });
    }

    get files(): readonly { readonly word: CommandWord; readonly path: Field; readonly operands: readonly CommandWord[] }[] {
        return this.collect('execute').map(({ argument, words: [word, ...operands] }) => ({ word, path: word.field.resolve(this.cwd), operands: [...operands, ...this.#follow(argument)] }));
    }

    get sources(): readonly Source[] {
        const isShell = Option.exists(this.usage, (usage) => usage.arguments.some(({ roles }) => roles.includes('shell')));
        const written = this.collect('script', 'shell').map(({ argument, words }): Source => {
            const [zero, ...operands] = argument.roles.includes('shell') ? this.#follow(argument) : [];
            return { from: { _tag: 'Text', text: Option.map(Option.all(words.map(Struct.get('text'))), Array.join(' ')) }, isShell: argument.roles.includes('shell'), zero: Option.fromUndefinedOr(zero), operands };
        });
        const filed = isShell ? this.files.map(({ word, path, operands }): Source => ({ from: { _tag: 'File', path }, isShell, zero: Option.some(word), operands })) : [];
        const fed = Option.toArray(this.input).flatMap(({ roles }): readonly Source[] => (roles.includes('script') || roles.includes('shell') ? [{ from: { _tag: 'Input' }, isShell: roles.includes('shell'), zero: Option.none(), operands: this.operands.map(({ word }) => word) }] : []));
        return [...written, ...filed, ...fed];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const meets = (flags: Arguments['flags']) => {
    const isGiven = (names: readonly string[]) => flags.some((bound) => bound.spells(...names));
    return ({ when, unless }: UsageArgument) => (when.length === 0 || isGiven(when)) && !isGiven(unless);
};
const patternsOf = ({ placeholders }: UsageArgument) => Option.toArray(placeholders).map(({ source }) => source);

// --- [FLAGS]

const open = (reading: Reading, { spelling, attached }: Occurrence, words: readonly CommandWord[], at: number): Reading => {
    const known = reading.usage.flag(spelling);
    const { spellings, arity } = Option.getOrElse(known, (): UsageFlag => ({ spellings: [spelling], arity: 'optional' }));
    const argument = reading.usage.value({ spellings });
    const { ends } = Option.getOrElse(argument, () => ({ ends: [] }));
    const inline = Option.toArray(attached).slice(0, arities[arity].attached);
    const candidates = words.slice(at + 1, at + 1 + arities[arity].total - inline.length);
    const following = Array.takeWhile(candidates, (word) => !word.spells(...ends));
    const flag = new FlagBinding({ spellings, spelling, spelled: words[at] ?? CommandWord.of(spelling), values: [...inline, ...following], argument, depth: reading.subcommands.length });
    const isDoubtful = Option.isNone(known) && inline.length === 0 && Option.exists(Array.get(words, at + 1), ({ text }) => !Option.exists(text, String.startsWith('-')));
    return { ...reading, flags: [...reading.flags, flag], next: at + 1 + following.length + (following.length < candidates.length ? 1 : 0), ambiguous: reading.ambiguous || isDoubtful };
};
const uncluster = (usage: Usage, word: CommandWord, written: string, at = 1): readonly Occurrence[] => {
    const isDynamic = Option.isNone(word.text);
    const letter = written.charAt(at);
    const rest = written.slice(at + 1);
    const literal = rest === '' ? Option.none() : Option.some(CommandWord.of(rest));
    const unknown = letter === '' && !isDynamic ? [] : [{ spelling: `-${written.slice(letter === '' ? 1 : at)}`, attached: Option.none() }];
    return Option.match(letter === '' ? Option.none() : usage.flag(`-${letter}`), {
        onNone: () => unknown,
        onSome: ({ arity }) => (arity === 'none' ? [{ spelling: `-${letter}`, attached: Option.none() }, ...uncluster(usage, word, written, at + 1)] : [{ spelling: `-${letter}`, attached: isDynamic ? Option.some(CommandWord.inexact(word.field.drop(at + 1))) : literal }]),
    });
};
const occurrences = (usage: Usage, word: CommandWord): readonly Occurrence[] => {
    const isLong = (name: string) => name.startsWith('--') || Option.exists(usage.flag(name), ({ spellings }) => spellings.includes(`-${name}`));
    const written = Option.getOrElse(word.text, () => word.field.prefix);
    const { name = '', equals } = /^(?<name>--?[^\-=][^=]*)(?<equals>=)?/v.exec(written)?.groups ?? {};
    const value = Option.match(word.text, { onNone: () => CommandWord.inexact(word.field.drop(name.length + 1)), onSome: (text) => CommandWord.of(text.slice(name.length + 1)) });
    const isWhole = Option.isSome(word.text) && Option.isSome(usage.flag(written));
    const clustered = isWhole || !/^-[^\-]/v.test(written) ? [{ spelling: written, attached: Option.none() }] : uncluster(usage, word, written);
    return isLong(name) && (equals !== undefined || Option.isSome(word.text)) ? [{ spelling: name, attached: equals === undefined ? Option.none() : Option.some(value) }] : clustered;
};
const bind = (reading: Reading, word: CommandWord, at: number, words: readonly CommandWord[]): Reading => {
    const { usage, operands, isEnded, subcommands } = reading;
    const written = Option.getOrElse(word.text, () => (/^-(?:[^\-]|-[^\-=][^=]*=)/v.test(word.field.prefix) ? word.field.prefix : ''));
    const isFlag = !isEnded && written.startsWith('-') && written.length > 1;
    const command = operands.length === 0 && !isEnded ? Option.flatMap(word.text, (text) => usage.command(text)) : Option.none();
    const placed = Option.match(command, { onNone: () => ({ ...reading, operands: [...operands, word], isEnded: isEnded || Option.contains(usage.interspersed, false) }), onSome: (inner) => ({ ...reading, usage: inner, subcommands: [...subcommands, word] }) });
    const flagged = () => (written === '--' ? { ...reading, isEnded: true, dashed: Option.some(operands.length) } : occurrences(usage, word).reduce((bound, occurrence) => open(bound, occurrence, words, at), reading));
    const read = isFlag ? flagged : () => placed;
    return at < reading.next ? reading : read();
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Arguments };
