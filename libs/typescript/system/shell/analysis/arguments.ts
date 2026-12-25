import { Array, Data, Number, Option, String, Struct } from 'effect';
import { CommandWord } from '#/analysis/command-word';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import { Usage } from '#/programs/usage';

// --- [VALUES] --------------------------------------------------------------------------

const arities = { none: { attached: 0, total: 0 }, optional: { attached: 1, total: 0 }, one: { attached: 1, total: 1 }, rest: { attached: 1, total: Infinity } } as const;
const counts = { one: { minimum: 1, maximum: 1 }, optional: { minimum: 0, maximum: 1 }, rest: { minimum: 0, maximum: Infinity }, before: { minimum: 0, maximum: 0 } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type UsageArgument = Usage['arguments'][number];
type UsageFlag = Usage['flags'][number];
type Bound = { readonly argument: UsageArgument; readonly words: readonly CommandWord[]; readonly isImplied: boolean };
type Occurrence = { readonly spelling: string; readonly attached: Option.Option<CommandWord> };
type Reading = Pick<Arguments, 'subcommands' | 'flags' | 'terminatorIndex' | 'ambiguous'> & { readonly usage: Usage; readonly operands: readonly CommandWord[]; readonly isEnded: boolean; readonly next: number };
type Source = { readonly from: Data.TaggedEnum<{ Text: { readonly text: Option.Option<string> }; File: { readonly path: Field }; Input: object }>; readonly isShell: boolean; readonly commandName: Option.Option<CommandWord>; readonly operands: readonly CommandWord[] };

class FlagBinding extends Data.Class<{ readonly spellings: UsageFlag['spellings']; readonly spelling: string; readonly word: CommandWord; readonly values: readonly CommandWord[]; readonly alternatives: readonly UsageArgument[]; readonly depth: number }> {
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
    readonly terminatorIndex: Option.Option<number>;
    readonly ambiguous: boolean;
    readonly cwd: Field;
}> {
    static parse(usage: Option.Option<Usage>, words: readonly CommandWord[], cwd: Field): Arguments {
        const start: Reading = { usage: Option.getOrElse(usage, () => Usage.blank), subcommands: [], flags: [], operands: [], terminatorIndex: Option.none(), isEnded: false, ambiguous: false, next: 1 };
        const { operands, ...read } = dashLetters(start.usage, words).reduce(bind, start);
        const declared = Option.getOrElse(read.usage.operands, () => []).filter(meets(read));
        const limits = { ...counts, before: { minimum: 0, maximum: Option.getOrElse(read.terminatorIndex, () => 0) } };
        const suffixes = Array.scanRight(declared, 0, (total, { count }) => total + limits[count].minimum);
        const [consumed, positional] = Array.mapAccum(declared, 0, (from, argument, index) => {
            const size = Number.clamp(operands.length - from - (suffixes[index + 1] ?? 0), limits[argument.count]);
            const isTaken = (word: CommandWord) => !word.spells(...argument.terminators) && (!argument.roles.includes('assignment') || Option.exists(word.text, (text) => Scope.assignment.test(text)));
            const accepted = Array.takeWhile(operands.slice(from, from + size), isTaken);
            return [from + accepted.length, { argument, words: accepted, isImplied: argument.count !== 'rest' || from === 0 }];
        });
        return new Arguments({ ...Struct.pick(read, ['subcommands', 'flags', 'terminatorIndex', 'ambiguous']), usage: Option.as(usage, read.usage), positional, extras: operands.slice(consumed), cwd });
    }

    // --- [WORDS]

    readonly #bound: readonly Bound[] = [...this.positional, ...this.flags.flatMap(({ alternatives, values }) => Option.toArray(Array.findFirst(alternatives, meets(this))).map((argument) => ({ argument, words: values, isImplied: true })))];

    readonly folder: Field = this.collect('directory')
        .flatMap(Struct.get('words'))
        .reduce((folder, { field }) => field.resolve(folder), this.cwd);

    get rest(): readonly CommandWord[] {
        return Option.match(this.terminatorIndex, { onNone: () => [], onSome: (count) => this.operands.slice(count).map(Struct.get('word')) });
    }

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

    #stream(side: 'input' | 'output' | 'clears'): Option.Option<UsageArgument> {
        return Option.filter(Option.flatMap(this.usage, Struct.get(side)), meets(this));
    }

    collect(...roles: UsageArgument['roles']): readonly { readonly argument: UsageArgument; readonly words: Array.NonEmptyReadonlyArray<CommandWord> }[] {
        return this.#bound.flatMap(({ argument, words }) => (Array.isReadonlyArrayNonEmpty(words) && argument.roles.some((role) => roles.includes(role)) ? [{ argument, words }] : []));
    }

    #follow(argument: UsageArgument): readonly CommandWord[] {
        const index = this.positional.findIndex((bound) => bound.argument === argument);
        return index === -1 ? [] : [...this.positional.slice(index + 1).flatMap(({ words }) => words), ...this.extras];
    }

    // --- [EFFECTS]

    get reads(): readonly Field[] {
        const urls = this.collect('host').flatMap(({ words }) => words.flatMap(({ field }) => (field.prefix.startsWith('file://') ? [field.drop('file://'.length)] : [])));
        return [...this.#paths('read', 'execute'), ...urls];
    }

    get writes(): readonly Field[] {
        const paths = this.#paths('write', 'create');
        const suffixes = this.collect('suffix').flatMap(({ words }) => words.flatMap(({ text }) => Option.toArray(Option.filter(text, String.isNonEmpty))));
        return [...paths, ...suffixes.flatMap((suffix) => paths.map((path) => Option.match(path.text, { onNone: () => Field.unknown(...path.origins), onSome: (text) => Field.known(backupPath(text, suffix)) })))];
    }

    get deletes(): readonly Field[] {
        return this.#paths('delete');
    }

    #paths(...roles: UsageArgument['roles']): readonly Field[] {
        const isStream = (word: CommandWord) => word.spells('-') && !roles.includes('delete');
        const isRemote = ({ remotes }: UsageArgument, { field }: CommandWord) => remotes && /^[^\/]+:/v.test(field.prefix);
        return this.#bound
            .filter(({ argument }) => argument.roles.some((role) => roles.includes(role)))
            .flatMap(({ argument, words, isImplied }) => {
                const paths = words
                    .filter((word) => !isStream(word) && !isRemote(argument, word))
                    .flatMap((word) => {
                        const path = word.field.resolve(argument.initial ? this.cwd : this.folder);
                        const isKept = roles.includes('delete') && (argument.isKept || Option.exists(word.text, (text) => /(?:^|\/)\.{1,2}\/*$/v.test(text)));
                        return [...(isKept ? [] : [path]), ...(argument.isRecursive ? Option.toArray(path.subtree) : [])];
                    });
                return argument.implicit && isImplied && words.length === 0 ? Option.toArray(this.folder.subtree) : paths;
            });
    }

    get host(): Option.Option<CommandWord> {
        return Option.map(Array.head(this.collect('host', 'container')), ({ words: [host] }) => host);
    }

    get cleared(): Option.Option<Parameter> {
        const clearedValue = Option.map(this.#stream('clears'), ({ roles }) => (roles.includes('unset') ? Parameter.unset : Parameter.unknown()));
        return Option.orElse(clearedValue, () => Option.as(this.host, Parameter.unknown()));
    }

    get environment(): readonly (readonly [name: string, value: Parameter])[] {
        const unset = this.collect('unset').flatMap(({ words }) => words.flatMap(({ text }) => Option.toArray(text)));
        const assigned = Array.getSomes(this.collect('assignment').flatMap(({ words }) => words.map((word) => word.split())));
        return [...unset.map((name) => [name, Parameter.unset] as const), ...assigned.flatMap(({ name, value }) => Option.toArray(value).map((parameter) => [name, parameter] as const))];
    }

    // --- [CODE]

    get opaque(): boolean {
        const isUnstated = Option.isNone(Option.flatMap(this.usage, Struct.get('operands')));
        return isUnstated || this.ambiguous || Array.isReadonlyArrayNonEmpty(this.extras) || this.collect('code').length > 0 || (!this.isShell && this.files.length > 0) || Option.exists(this.input, ({ roles }) => roles.includes('code') || (roles.includes('command') && this.commands.length === 0));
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
            const substitutions = words.map((word) => {
                const { field, isFed } = Option.match(word.text, { onNone: () => word.field, onSome: Field.known }).fill(pattern, input);
                return { word: new CommandWord({ ...word, field }), isFed };
            });
            return [...substitutions.map(Struct.get('word')), ...(argument.isInputAppended && !substitutions.some(Struct.get('isFed')) ? [CommandWord.inexact(Field.unknown(input))] : [])];
        });
    }

    get files(): readonly { readonly word: CommandWord; readonly path: Field; readonly operands: readonly CommandWord[] }[] {
        return this.collect('execute').map(({ argument, words: [word, ...operands] }) => ({ word, path: word.field.resolve(this.folder), operands: [...operands, ...this.#follow(argument)] }));
    }

    get isShell(): boolean {
        return Option.exists(this.usage, (usage) => usage.arguments.some(({ roles }) => roles.includes('shell')));
    }

    get sources(): readonly Source[] {
        const scriptArguments = this.collect('script', 'shell').filter(({ words: [word] }) => !word.spells('-'));
        const scriptSources = scriptArguments.map(({ argument, words }): Source => {
            const [commandName, ...operands] = argument.roles.includes('shell') ? this.#follow(argument) : [];
            return { from: { _tag: 'Text', text: Option.map(Option.all(words.map(Struct.get('text'))), Array.join(' ')) }, isShell: argument.roles.includes('shell'), commandName: Option.fromUndefinedOr(commandName), operands };
        });
        const fileSources = this.isShell ? this.files.map(({ word, path, operands }): Source => ({ from: { _tag: 'File', path }, isShell: true, commandName: Option.some(word), operands })) : [];
        const inputSources = Option.toArray(this.input).flatMap(({ roles }): readonly Source[] => (roles.includes('script') || roles.includes('shell') ? [{ from: { _tag: 'Input' }, isShell: roles.includes('shell'), commandName: Option.none(), operands: this.operands.map(({ word }) => word) }] : []));
        return [...scriptSources, ...fileSources, ...inputSources];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const meets = ({ flags, terminatorIndex }: Pick<Arguments, 'flags' | 'terminatorIndex'>) => {
    const isGiven = (names: readonly string[]) => (names.includes('--') && Option.isSome(terminatorIndex)) || flags.some((bound) => bound.spells(...names));
    return ({ when, unless, only }: UsageArgument) => (when.length === 0 || isGiven(when)) && !isGiven(unless) && (only.length === 0 || flags.every((bound) => bound.spells(...only)));
};
const backupPath = (path: string, suffix: string) => {
    const nameStart = path.lastIndexOf('/') + 1;
    return suffix.includes('*') ? `${path.slice(0, nameStart)}${suffix.replaceAll('*', path.slice(nameStart))}` : `${path}${suffix}`;
};
const patternsOf = ({ placeholders }: UsageArgument) => Option.toArray(placeholders).map(({ source }) => source);

// --- [FLAGS]

const dashLetters = (usage: Usage, [program, letters, ...others]: readonly CommandWord[]): readonly CommandWord[] => {
    const cluster = Option.contains(usage.undashed, true) ? Option.filter(Option.fromUndefinedOr(letters?.text).pipe(Option.flatten), (text) => /^[A-Za-z]+$/v.test(text)) : Option.none<string>();
    const [following, flagWords] = Array.mapAccum([...Option.getOrElse(cluster, () => '')], others, (left, letter) => {
        const values = Option.exists(usage.flag(`-${letter}`), ({ arity }) => arities[arity].total === 1) ? left.slice(0, 1) : [];
        return [left.slice(values.length), [CommandWord.of(`-${letter}`), ...values]];
    });
    const letterWords = Option.isSome(cluster) ? flagWords.flat() : Array.fromNullishOr(letters);
    return [...Array.fromNullishOr(program), ...letterWords, ...following];
};
const open = (reading: Reading, { spelling, attached }: Occurrence, words: readonly CommandWord[], index: number): Reading => {
    const declaredFlag = reading.usage.flag(spelling);
    const { spellings, arity } = Option.getOrElse(declaredFlag, (): UsageFlag => ({ spellings: [spelling], arity: 'optional' }));
    const alternatives = reading.usage.value({ spellings });
    const terminators = alternatives.flatMap(Struct.get('terminators'));
    const inline = Option.toArray(attached).slice(0, arities[arity].attached);
    const total = arity === 'optional' && words[index + 1]?.spells('') === true ? 1 : arities[arity].total;
    const candidates = words.slice(index + 1, index + 1 + total - inline.length);
    const following = Array.takeWhile(candidates, (word) => !word.spells(...terminators));
    const flag = new FlagBinding({ spellings, spelling, word: words[index] ?? CommandWord.of(spelling), values: [...inline, ...following], alternatives, depth: reading.subcommands.length });
    const isDoubtful = Option.isNone(declaredFlag) && inline.length === 0 && Option.exists(Array.get(words, index + 1), ({ text }) => !Option.exists(text, String.startsWith('-')));
    return { ...reading, flags: [...reading.flags, flag], next: index + 1 + following.length + (following.length < candidates.length ? 1 : 0), ambiguous: reading.ambiguous || isDoubtful };
};
const uncluster = (usage: Usage, word: CommandWord, text: string, index = 1): readonly Occurrence[] => {
    const isDynamic = Option.isNone(word.text);
    const letter = text.charAt(index);
    const rest = text.slice(index + 1);
    const literal = rest === '' ? Option.none() : Option.some(CommandWord.of(rest));
    const unknown = letter === '' && !isDynamic ? [] : [{ spelling: `-${text.slice(letter === '' ? 1 : index)}`, attached: Option.none() }];
    return Option.match(letter === '' ? Option.none() : usage.flag(`-${letter}`), {
        onNone: () => unknown,
        onSome: ({ arity }) => (arities[arity].attached === 0 ? [{ spelling: `-${letter}`, attached: Option.none() }, ...uncluster(usage, word, text, index + 1)] : [{ spelling: `-${letter}`, attached: isDynamic ? Option.some(CommandWord.inexact(word.field.drop(index + 1))) : literal }]),
    });
};
const occurrences = (usage: Usage, word: CommandWord): readonly Occurrence[] => {
    const isLong = (name: string) => name.startsWith('--') || Option.exists(usage.flag(name), ({ spellings }) => spellings.includes(`-${name}`));
    const spelling = Option.getOrElse(word.text, () => word.field.prefix);
    const { name = '', equals } = /^(?<name>--?[^\-=][^=]*)(?<equals>=)?/v.exec(spelling)?.groups ?? {};
    const value = Option.match(word.text, { onNone: () => CommandWord.inexact(word.field.drop(name.length + 1)), onSome: (text) => CommandWord.of(text.slice(name.length + 1)) });
    const isWhole = Option.isSome(word.text) && Option.isSome(usage.flag(spelling));
    const clustered = isWhole || !/^-[^\-]/v.test(spelling) ? [{ spelling, attached: Option.none() }] : uncluster(usage, word, spelling);
    return isLong(name) && (equals !== undefined || Option.isSome(word.text)) ? [{ spelling: name, attached: equals === undefined ? Option.none() : Option.some(value) }] : clustered;
};
const bind = (reading: Reading, word: CommandWord, index: number, words: readonly CommandWord[]): Reading => {
    const { usage, operands, isEnded, subcommands } = reading;
    const spelling = Option.getOrElse(word.text, () => (/^-(?:[^\-]|-[^\-=][^=]*=)/v.test(word.field.prefix) ? word.field.prefix : ''));
    const isFlag = !isEnded && spelling.startsWith('-') && spelling.length > 1;
    const command = operands.length === 0 && !isEnded ? Option.flatMap(word.text, (text) => usage.command(text)) : Option.none();
    const withOperand = Option.match(command, { onNone: () => ({ ...reading, operands: [...operands, word], isEnded: isEnded || Option.exists(usage.interspersed, (count) => operands.length >= count) }), onSome: (inner) => ({ ...reading, usage: inner, subcommands: [...subcommands, word] }) });
    const withFlags = () => (spelling === '--' ? { ...reading, isEnded: true, terminatorIndex: Option.some(operands.length) } : occurrences(usage, word).reduce((bound, occurrence) => open(bound, occurrence, words, index), reading));
    const read = isFlag ? withFlags : () => withOperand;
    return index < reading.next ? reading : read();
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Arguments };
