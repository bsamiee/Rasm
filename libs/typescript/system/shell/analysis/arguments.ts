import { Array, Data, Function, Match, Number, Option, Predicate, Record, String, Struct } from 'effect';
import type { Word } from 'sh-syntax';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import { Usage, type UsageFlag, type UsageArgument } from '#/programs/usage';

// --- [VALUES] --------------------------------------------------------------------------

const arities = { none: { attached: 0, following: 0 }, optional: { attached: 1, following: 0 }, one: { attached: 1, following: 1 }, rest: { attached: 1, following: Infinity } } as const;
const counts = { one: { minimum: 1, maximum: 1 }, optional: { minimum: 0, maximum: 1 }, rest: { minimum: 0, maximum: Infinity } } as const;
const effects = { reads: ['read', 'execute'], writes: ['write', 'create'], deletes: ['delete'] } as const;
const valued = /^--?[^\-=][^=]*=/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Bound = { readonly argument: UsageArgument; readonly words: readonly CommandWord[] };
type Occurrence = Pick<FlagBinding, 'spelling' | 'spelled'> & { readonly attached: Option.Option<CommandWord> };
type Reading = Pick<Arguments, 'subcommands' | 'flags' | 'ambiguous'> & { readonly usage: Usage; readonly operands: readonly CommandWord[]; readonly dashed: Option.Option<number>; readonly ended: boolean; readonly doubted: boolean; readonly taking: number; readonly ends: readonly string[] };

class CommandWord extends Data.Class<{ readonly field: Field; readonly exact: boolean; readonly node: Option.Option<Word> }> {
    static of(text: string): CommandWord {
        return new CommandWord({ field: Field.known(text), exact: true, node: Option.none() });
    }

    static inexact(field: Field): CommandWord {
        return new CommandWord({ field, exact: false, node: Option.none() });
    }

    get text(): Option.Option<string> {
        return this.exact ? this.field.text : Option.none();
    }

    get parameter(): Parameter {
        return Parameter.from(this.text, this.field.origins);
    }

    spells(...words: readonly string[]): boolean {
        return Option.exists(this.text, (text) => words.includes(text));
    }
}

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
    static word(input: string | ConstructorParameters<typeof CommandWord>[0]): CommandWord {
        return Predicate.isString(input) ? CommandWord.of(input) : new CommandWord(input);
    }

    static parse(usage: Option.Option<Usage>, words: readonly CommandWord[], cwd: Field): Arguments {
        const start: Reading = { usage: Option.getOrElse(usage, () => Usage.blank), subcommands: [], flags: [], operands: [], dashed: Option.none(), ended: false, ambiguous: false, doubted: false, taking: 0, ends: [] };
        const read = words.slice(1).reduce(bind, start);
        const declared = Option.getOrElse(read.usage.operands, () => []).filter(meets(read.flags));
        const suffixes = Array.scanRight(declared, 0, (total, { count }) => total + counts[count].minimum);
        const [consumed, positional] = Array.mapAccum(declared, 0, (from, argument, at) => {
            const size = Number.clamp(read.operands.length - from - (suffixes[at + 1] ?? 0), counts[argument.count]);
            const candidates = read.operands.slice(from, from + size);
            const accepted = argument.roles.includes('assignment') ? Array.takeWhile(candidates, ({ text }) => Option.exists(text, (held) => Scope.assignment.test(held))) : candidates;
            return [from + accepted.length, { argument, words: accepted }];
        });
        return new Arguments({ usage: Option.as(usage, read.usage), subcommands: read.subcommands, flags: read.flags, positional, extras: read.operands.slice(consumed), rest: Option.match(read.dashed, { onNone: () => [], onSome: (at) => read.operands.slice(at) }), ambiguous: read.ambiguous, cwd });
    }

    // --- [WORDS]

    get operands(): readonly { readonly word: CommandWord; readonly roles: UsageArgument['roles'] }[] {
        return [...this.positional.flatMap(({ argument, words }) => words.map((word) => ({ word, roles: argument.roles }))), ...this.extras.map((word) => ({ word, roles: [] }))];
    }

    get input(): Option.Option<UsageArgument> {
        const fed = this.operands.some(({ word, roles }) => (roles.includes('read') && !word.spells('-')) || roles.includes('script') || roles.includes('shell'));
        return fed ? Option.none() : this.#stream('input');
    }

    get output(): Option.Option<UsageArgument> {
        return this.#stream('output');
    }

    #stream(side: 'input' | 'output'): Option.Option<UsageArgument> {
        return Option.filter(Option.flatMap(this.usage, Struct.get(side)), meets(this.flags));
    }

    collect(...roles: UsageArgument['roles']): readonly { readonly argument: UsageArgument; readonly words: Array.NonEmptyReadonlyArray<CommandWord> }[] {
        return gather(this).flatMap(({ argument, words }) => (Array.isReadonlyArrayNonEmpty(words) && argument.roles.some((role) => roles.includes(role)) ? [{ argument, words }] : []));
    }

    follow(argument: UsageArgument): readonly CommandWord[] {
        const at = this.positional.findIndex((bound) => bound.argument === argument);
        return at === -1 ? [] : [...this.positional.slice(at + 1).flatMap(({ words }) => words), ...this.extras];
    }

    // --- [EFFECTS]

    get effects(): Record.ReadonlyRecord<keyof typeof effects, readonly Field[]> {
        return touch(this);
    }

    get host(): Option.Option<CommandWord> {
        return Option.map(Array.head(this.collect('host')), ({ words: [host] }) => host);
    }

    // --- [CODE]

    get opaque(): boolean {
        return Option.isNone(this.usage) || this.ambiguous || this.collect('code').length > 0 || Option.exists(this.input, ({ roles }) => roles.includes('command') || roles.includes('code'));
    }

    get code(): readonly CommandWord[] {
        return this.collect('shell', 'script', 'code', 'variable').flatMap(({ words }) => words);
    }

    get commands(): readonly (readonly CommandWord[])[] {
        const placeholders = gather(this).filter(({ argument }) => argument.roles.includes('placeholder'));
        const tokens = placeholders.flatMap(({ argument, words }) => [...argument.placeholders.pipe(Option.map(Struct.get('source')), Option.toArray), ...words.flatMap(({ text }) => text.pipe(Option.filter(String.isNonEmpty), Option.toArray).map(RegExp.escape))]);
        const origin = Origin.Input();
        return this.collect('command').map(({ argument, words }) => {
            const sources = [...argument.placeholders.pipe(Option.map(Struct.get('source')), Option.toArray), ...tokens];
            const pattern = new RegExp(sources.length === 0 ? '(?!)' : sources.map((source) => `(?:${source})`).join('|'), 'gu');
            const filled = words.map((word) => {
                const pieces = Option.match(word.text, { onNone: () => word.field.pieces, onSome: (text) => Field.known(text).pieces }).map((piece) => ({ piece, found: piece._tag === 'Text' ? Array.fromIterable(piece.text.matchAll(pattern)) : [] }));
                const found = pieces.flatMap(Struct.get('found'));
                const substituted = () => new CommandWord({ ...word, field: new Field({ pieces: pieces.flatMap(({ piece, found: held }) => (piece._tag === 'Text' && held.length > 0 ? Field.substitute(piece.text, held, origin) : [piece])), matching: Option.none() }) });
                return { word: found.length === 0 ? word : substituted(), fed: found.some(({ groups }) => groups?.['literal'] === undefined) };
            });
            return [...filled.map(Struct.get('word')), ...(argument.appends && !filled.some(Struct.get('fed')) ? [CommandWord.inexact(Field.unknown(origin))] : [])];
        });
    }

    get scripts(): readonly { readonly text: Option.Option<string>; readonly shell: boolean; readonly zero: Option.Option<CommandWord>; readonly operands: readonly CommandWord[] }[] {
        return this.collect('script', 'shell').map(({ argument, words }) => {
            const shell = argument.roles.includes('shell');
            const [zero, ...operands] = shell ? this.follow(argument) : [];
            return { text: Option.map(Option.all(words.map(Struct.get('text'))), Array.join(' ')), shell, zero: Option.fromUndefinedOr(zero), operands };
        });
    }

    get files(): readonly { readonly path: Field; readonly shell: boolean; readonly zero: Option.Option<CommandWord>; readonly operands: readonly CommandWord[] }[] {
        const shell = Option.exists(this.usage, ({ operands, values, input }) => [...Option.getOrElse(operands, () => []), ...Record.values(values), ...Option.toArray(input)].some(({ roles }) => roles.includes('shell')));
        return this.collect('execute').map(({ argument, words: [file, ...operands] }) => ({ path: file.field.resolve(this.cwd), shell, zero: Option.some(file), operands: [...operands, ...this.follow(argument)] }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SLOTS]

const meets = (flags: Arguments['flags']) => {
    const spelled = (names: readonly string[]) => flags.some((bound) => bound.spells(...names));
    return ({ when, unless }: UsageArgument) => (when.length === 0 || spelled(when)) && !spelled(unless);
};
const gather = Function.memoize(({ positional, flags }: Arguments): readonly Bound[] => [...positional, ...flags.flatMap(({ argument, values }) => Option.toArray(argument).map((held) => ({ argument: held, words: values })))]);
const touch = Function.memoize((held: Arguments) =>
    Record.map(effects, (roles) =>
        held.collect(...roles).flatMap(({ argument, words }) =>
            words.flatMap(({ field }) => {
                const path = field.resolve(held.cwd);
                return [path, ...(argument.tree ? Option.toArray(path.subtree) : [])];
            }),
        ),
    ),
);

// --- [FLAGS]

const open = (state: Reading, flag: UsageFlag, { spelling, spelled, attached }: Occurrence): Reading => {
    const values = Option.toArray(attached).slice(0, arities[flag.arity].attached);
    const argument = state.usage.value(flag);
    const ends = Option.match(argument, { onNone: () => [], onSome: Struct.get('ends') });
    return { ...state, flags: [...state.flags, new FlagBinding({ spellings: flag.spellings, spelling, spelled, values, argument, depth: state.subcommands.length })], taking: arities[flag.arity].following - values.length, ends };
};
const doubt = (state: Reading, occurrence: Occurrence): Reading => ({ ...open(state, { spellings: [occurrence.spelling], arity: 'optional' }, occurrence), doubted: Option.isNone(occurrence.attached) });
const settle = (state: Reading, occurrence: Occurrence): Reading => Option.match(state.usage.flag(occurrence.spelling), { onNone: () => doubt(state, occurrence), onSome: (flag) => open(state, flag, occurrence) });
const uncluster = (state: Reading, spelled: CommandWord, letters: readonly string[], at = 0): Reading => {
    const [letter = '', ...others] = letters.slice(at);
    const isDynamic = Option.isNone(spelled.text);
    const rest = others.join('');
    const inline = isDynamic ? CommandWord.inexact(spelled.field.drop(at + 2)) : CommandWord.of(rest);
    return Option.match(letter === '' ? Option.none() : state.usage.flag(`-${letter}`), {
        onNone: () => (letter === '' && !isDynamic ? state : doubt(state, { spelling: `-${letter === '' ? letters.join('') : `${letter}${rest}`}`, spelled, attached: Option.none() })),
        onSome: (flag) => {
            const lone = arities[flag.arity].attached === 0;
            const next = open(state, flag, { spelling: `-${letter}`, spelled, attached: !lone && (isDynamic || rest !== '') ? Option.some(inline) : Option.none() });
            return lone ? uncluster(next, spelled, letters, at + 1) : next;
        },
    });
};
const read = (prior: Reading, word: CommandWord) => {
    const state = { ...prior, doubted: false, ambiguous: prior.ambiguous || (prior.doubted && !Option.exists(word.text, String.startsWith('-'))) };
    const isLong = (name: string) => name.startsWith('--') || Option.exists(state.usage.flag(name), ({ spellings }) => spellings.includes(`-${name}`));
    const { text } = word;
    const prefix = Option.isNone(text) ? word.field.prefix : '';
    const lead = Option.filter(Option.fromUndefinedOr(valued.exec(prefix)?.[0]), (opening) => isLong(opening.slice(0, -1)));
    const isCluster = Option.isNone(lead) && /^-[^\-]/v.test(prefix);
    const written = Option.getOrElse(Option.firstSomeOf([text, lead]), () => (isCluster ? prefix : ''));
    const [name = '', ...values] = written.split('=');
    const inline = values.length === 0 ? Option.none() : Option.some(CommandWord.of(values.join('=')));
    const attached = Option.match(lead, { onNone: () => inline, onSome: ({ length }) => Option.some(CommandWord.inexact(word.field.drop(length))) });
    const command = state.operands.length === 0 && !state.ended ? Option.flatMap(text, (held) => state.usage.command(held)) : Option.none();
    const letters = Array.fromIterable(written.slice(1));
    return { state, command, written, name, attached, letters, taking: prior.taking > 0, flagged: !state.ended && written.startsWith('-') && written.length > 1, closing: written === '--', long: isLong(name), whole: !isCluster && Option.isSome(state.usage.flag(written)) };
};
const bind: (prior: Reading, word: CommandWord) => Reading = Match.fn(read).pipe(
    Match.withReturnType<Reading>(),
    Match.when({ taking: true }, (_, prior, word) => (word.spells(...prior.ends) ? { ...prior, taking: 0 } : { ...prior, taking: prior.taking - 1, flags: prior.flags.map((held, at) => (at === prior.flags.length - 1 ? new FlagBinding({ ...held, values: [...held.values, word] }) : held)) })),
    Match.when({ flagged: false }, ({ state, command }, _, word) => Option.match(command, { onNone: () => ({ ...state, operands: [...state.operands, word], ended: state.ended || Option.contains(state.usage.interspersed, false) }), onSome: (usage) => ({ ...state, usage, subcommands: [...state.subcommands, word] }) })),
    Match.when({ closing: true }, ({ state }) => ({ ...state, ended: true, dashed: Option.some(state.operands.length) })),
    Match.when({ long: true }, ({ state, name, attached }, _, word) => settle(state, { spelling: name, spelled: word, attached })),
    Match.when({ whole: true }, ({ state, written }, _, word) => settle(state, { spelling: written, spelled: word, attached: Option.none() })),
    Match.orElse(({ state, letters }, _, word) => uncluster(state, word, letters)),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Arguments, type CommandWord, type FlagBinding };
