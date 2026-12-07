import { Array, Boolean, Data, Function, Match, Option, Predicate, Record, String, Struct } from 'effect';
import type { Word } from 'sh-syntax';
import { Binding } from '#/evaluation/binding';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Usage } from '#/programs/usage';

// --- [TYPES] ---------------------------------------------------------------------------

type Flag = Usage['flags'][number];
type Slot = Usage['values'][string];
interface WordInput {
    readonly field: Field;
    readonly exact: boolean;
    readonly node: Option.Option<Word>;
}
interface Argument {
    readonly slot: Slot;
    readonly words: readonly CommandWord[];
}
interface Reading extends Pick<Arguments, 'subcommands' | 'flags' | 'ambiguous'> {
    readonly usage: Usage;
    readonly operands: readonly CommandWord[];
    readonly dashed: Option.Option<number>;
    readonly ended: boolean;
    readonly doubted: boolean;
    readonly taking: number;
    readonly ends: readonly string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const arities = { none: { attached: 0, following: 0 }, optional: { attached: 1, following: 0 }, one: { attached: 1, following: 1 }, rest: { attached: 1, following: Number.POSITIVE_INFINITY } } as const;
const counts = { one: { least: 1, most: 1 }, optional: { least: 0, most: 1 }, rest: { least: 0, most: Number.POSITIVE_INFINITY } } as const;
const effects = { reads: ['read', 'execute'], writes: ['write', 'create'], deletes: ['delete'] } as const;
const assignment = /^[A-Za-z_]\w*=/u;
const valued = /^--?[^-=][^=]*=/u;

// --- [MODELS] --------------------------------------------------------------------------

class CommandWord extends Data.Class<WordInput> {
    static of(text: string): CommandWord {
        return new CommandWord({ field: Field.known(text), exact: true, node: Option.none() });
    }

    get text(): Option.Option<string> {
        return Option.filter(this.field.text, () => this.exact);
    }

    get binding(): Binding {
        return Binding.from(this.text, this.field.origins);
    }

    test(pattern: RegExp): boolean {
        return Option.exists(this.text, (text) => pattern.test(text));
    }

    spells(...words: readonly string[]): boolean {
        return Option.exists(this.text, (text) => words.includes(text));
    }
}

class FlagBinding extends Data.Class<{
    readonly spellings: Flag['spellings'];
    readonly spelling: string;
    readonly spelled: CommandWord;
    readonly values: readonly CommandWord[];
    readonly slot: Option.Option<Slot>;
    readonly depth: number;
}> {
    spells(...names: readonly string[]): boolean {
        return this.spellings.some((spelling) => names.includes(spelling));
    }
}

class Arguments extends Data.Class<{
    readonly usage: Option.Option<Usage>;
    readonly subcommands: readonly CommandWord[];
    readonly flags: readonly FlagBinding[];
    readonly positional: readonly Argument[];
    readonly extras: readonly CommandWord[];
    readonly rest: readonly CommandWord[];
    readonly ambiguous: boolean;
    readonly cwd: Field;
}> {
    // --- [CONSTRUCTION]

    static word(input: string | WordInput): CommandWord {
        return Predicate.isString(input) ? CommandWord.of(input) : toWord(input);
    }

    static parse(usage: Option.Option<Usage>, words: readonly WordInput[], cwd: Field): Arguments {
        const read = words
            .slice(1)
            .map(toWord)
            .reduce(step, { usage: Option.getOrElse(usage, () => Usage.blank), subcommands: [], flags: [], operands: [], dashed: Option.none(), ended: false, ambiguous: false, doubted: false, taking: 0, ends: [] });
        const slots = Option.getOrElse(read.usage.operands, () => []).filter(meets(read.flags));
        const [extras, positional] = Array.mapAccum(slots, read.operands, (left, slot, at) => {
            const fitting = slot.roles.includes('assignment') ? Array.takeWhile(left, (word) => word.test(assignment)) : left;
            const reserved = slots.slice(at + 1).filter(({ count }) => counts[count].least > 0).length;
            const taken = Math.min(fitting.length, counts[slot.count].most, Math.max(counts[slot.count].least, left.length - reserved));
            return [left.slice(taken), { slot, words: left.slice(0, taken) }];
        });
        return new Arguments({
            usage: Option.as(usage, read.usage),
            subcommands: read.subcommands,
            flags: read.flags,
            positional,
            extras,
            rest: Option.match(read.dashed, { onNone: () => [], onSome: (at) => read.operands.slice(at) }),
            ambiguous: read.ambiguous,
            cwd,
        });
    }

    // --- [WORDS]

    get operands(): readonly { readonly word: CommandWord; readonly roles: Slot['roles'] }[] {
        return [...this.positional.flatMap(({ slot, words }) => words.map((word) => ({ word, roles: slot.roles }))), ...this.extras.map((word) => ({ word, roles: [] }))];
    }

    get all(): readonly Argument[] {
        return gather(this);
    }

    get input(): Option.Option<Slot> {
        const fed = this.operands.some(({ word, roles }) => (roles.includes('read') && !word.spells('-')) || roles.includes('script') || roles.includes('shell'));
        return fed ? Option.none() : this.usage.pipe(Option.flatMap(Struct.get('input')), Option.filter(meets(this.flags)));
    }

    get output(): Option.Option<Slot> {
        return this.usage.pipe(Option.flatMap(Struct.get('output')), Option.filter(meets(this.flags)));
    }

    collect(...roles: Slot['roles']): readonly { readonly slot: Slot; readonly words: Array.NonEmptyReadonlyArray<CommandWord> }[] {
        return this.all.flatMap(({ slot, words }) => (Array.isReadonlyArrayNonEmpty(words) && slot.roles.some((role) => roles.includes(role)) ? [{ slot, words }] : []));
    }

    follow(slot: Slot): readonly CommandWord[] {
        const at = this.positional.findIndex((argument) => argument.slot === slot);
        return at === -1 ? [] : [...this.positional.slice(at + 1).flatMap(({ words }) => words), ...this.extras];
    }

    // --- [EFFECTS]

    get effects(): Record.ReadonlyRecord<keyof typeof effects, readonly Field[]> {
        return touch(this);
    }

    get host(): Option.Option<CommandWord> {
        return Option.flatMap(Array.head(this.collect('host')), ({ words }) => Array.head(words));
    }

    get opaque(): boolean {
        return Option.isNone(this.usage) || this.ambiguous || Array.isReadonlyArrayNonEmpty(this.collect('code')) || Option.exists(this.input, ({ roles }) => roles.includes('command') || roles.includes('code'));
    }

    // --- [CODE]

    get code(): readonly CommandWord[] {
        return this.collect('shell', 'script', 'code', 'variable').flatMap(({ words }) => words);
    }

    get commands(): readonly (readonly CommandWord[])[] {
        const placeholders = this.all.filter(({ slot }) => slot.roles.includes('placeholder'));
        const named = [
            ...placeholders.flatMap(({ slot }) => Option.toArray(slot.holes)).map(({ source }) => source),
            ...placeholders
                .flatMap(({ words }) => Array.getSomes(words.map(({ text }) => text)))
                .filter(String.isNonEmpty)
                .map(RegExp.escape),
        ];
        const origin = Origin.Input();
        return this.collect('command').map(({ slot, words }) => {
            const sources = [...Option.toArray(slot.holes).map(({ source }) => source), ...named];
            const pattern = Array.isReadonlyArrayEmpty(sources) ? Option.none() : Option.some(new RegExp(sources.map((source) => `(?:${source})`).join('|'), 'gu'));
            const expanded = Option.match(pattern, {
                onNone: () => words.map((word) => ({ word, fed: false })),
                onSome: (regex) => words.map((word) => substituteWord(word, regex, origin)),
            });
            const filled = expanded.map(({ word }) => word);
            const fed = expanded.some((item) => item.fed);
            return fed || !slot.appends ? filled : [...filled, new CommandWord({ field: Field.unknown(origin), exact: false, node: Option.none() })];
        });
    }

    get scripts(): readonly { readonly text: Option.Option<string>; readonly shell: boolean; readonly zero: Option.Option<CommandWord>; readonly operands: readonly CommandWord[] }[] {
        return this.collect('script', 'shell').map(({ slot, words }) => {
            const [shell, after] = [slot.roles.includes('shell'), this.follow(slot)];
            return { text: Option.map(Option.all(words.map(({ text }) => text)), Array.join(' ')), shell, zero: Option.filter(Array.head(after), () => shell), operands: shell ? after.slice(1) : [] };
        });
    }

    get files(): readonly { readonly path: Field; readonly shell: boolean; readonly zero: Option.Option<CommandWord>; readonly operands: readonly CommandWord[] }[] {
        const shell = Option.exists(this.usage, ({ operands, values, input }) => [...Option.getOrElse(operands, Array.empty), ...Record.values(values), ...Option.toArray(input)].some(({ roles }) => roles.includes('shell')));
        return this.collect('execute').map(({ slot, words }) => ({ path: Array.headNonEmpty(words).field.resolve(this.cwd), shell, zero: Option.some(Array.headNonEmpty(words)), operands: [...Array.tailNonEmpty(words), ...this.follow(slot)] }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toWord = (input: WordInput): CommandWord => (input instanceof CommandWord ? input : new CommandWord(input));
const substituteWord = (word: CommandWord, pattern: RegExp, origin: Origin): { readonly word: CommandWord; readonly fed: boolean } =>
    Option.match(word.text, {
        onSome: (text) => {
            const found = text.matchAll(pattern).toArray();
            return Array.isReadonlyArrayNonEmpty(found) ? { word: new CommandWord({ field: Field.substitute(text, found, origin), exact: word.exact, node: word.node }), fed: found.some(({ groups }) => groups?.['literal'] === undefined) } : { word, fed: false };
        },
        onNone: () => {
            const parts = word.field.pieces.map((piece): { readonly pieces: Field['pieces']; readonly matched: boolean; readonly fed: boolean } =>
                Match.value(piece).pipe(
                    Match.tag('Text', ({ text }) => {
                        const found = text.matchAll(pattern).toArray();
                        return Array.isReadonlyArrayNonEmpty(found) ? { pieces: Field.substitute(text, found, origin).pieces, matched: true, fed: found.some(({ groups }) => groups?.['literal'] === undefined) } : { pieces: [piece], matched: false, fed: false };
                    }),
                    Match.orElse(() => ({ pieces: [piece], matched: false, fed: false })),
                ),
            );
            return parts.some(({ matched }) => matched) ? { word: new CommandWord({ field: new Field({ pieces: parts.flatMap(({ pieces }) => pieces), matching: Option.none() }), exact: word.exact, node: word.node }), fed: parts.some(({ fed }) => fed) } : { word, fed: false };
        },
    });
const meets = (flags: Arguments['flags']) => {
    const spelled = (names: readonly string[]) => flags.some((bound) => bound.spells(...names));
    return (slot: Slot) => (Array.isReadonlyArrayEmpty(slot.when) || spelled(slot.when)) && !spelled(slot.unless);
};
const reach =
    (cwd: Field) =>
    ({ slot, words }: Argument): readonly Field[] =>
        words.flatMap((word) => {
            const field = word.field.resolve(cwd);
            return [field, ...Option.toArray(slot.tree ? field.subtree : Option.none())];
        });
const gather = Function.memoize((held: Arguments): readonly Argument[] => [...held.positional, ...held.flags.flatMap((bound) => Option.match(bound.slot, { onNone: Array.empty<Argument>, onSome: (slot) => [{ slot, words: bound.values }] }))]);
const touch = Function.memoize((held: Arguments) => Record.map(effects, (roles) => held.collect(...roles).flatMap(reach(held.cwd))));
const open = (state: Reading, flag: Flag, spelling: string, spelled: CommandWord, attached: Option.Option<CommandWord>): Reading => {
    const values = attached.pipe(Option.toArray, Array.take(arities[flag.arity].attached));
    const slot = state.usage.value(flag);
    const ends = Option.match(slot, { onNone: () => [], onSome: (held) => held.ends });
    return { ...state, flags: [...state.flags, new FlagBinding({ spellings: flag.spellings, spelling, spelled, values, slot, depth: state.subcommands.length })], taking: arities[flag.arity].following - values.length, ends };
};
const doubt = (state: Reading, spelled: CommandWord, name: string, attached: Option.Option<CommandWord>): Reading => ({ ...open(state, { spellings: Array.of(name), arity: 'optional' }, name, spelled, attached), doubted: Option.isNone(attached) });
const fill = (state: Reading, word: CommandWord): Reading =>
    word.spells(...state.ends)
        ? { ...state, taking: 0 }
        : {
              ...state,
              taking: state.taking - 1,
              flags: Option.getOrElse(
                  Array.modify(state.flags, state.flags.length - 1, (held) => new FlagBinding({ ...held, values: [...held.values, word] })),
                  () => state.flags,
              ),
          };
const place = (state: Reading, word: CommandWord): Reading =>
    Option.match(Array.isReadonlyArrayEmpty(state.operands) && !state.ended ? Option.flatMap(word.text, (name) => state.usage.command(name)) : Option.none(), {
        onNone: () => ({ ...state, operands: [...state.operands, word], ended: state.ended || !Option.getOrElse(state.usage.interspersed, () => true) }),
        onSome: (usage) => ({ ...state, usage, subcommands: [...state.subcommands, word] }),
    });
const uncluster = (state: Reading, spelled: CommandWord, letters: readonly string[], dynamic: boolean): Reading => {
    const { read, open: unbound } = letters.reduce(
        ({ read: held, open: more }, letter, at) =>
            Boolean.match(more, {
                onFalse: () => ({ read: held, open: more }),
                onTrue: () =>
                    Option.match(held.usage.flag(`-${letter}`), {
                        onNone: () => ({ read: doubt(held, spelled, `-${letters.slice(at).join('')}`, Option.none()), open: false }),
                        onSome: (flag) => {
                            const [lone, value] = [arities[flag.arity].attached === 0, letters.slice(at + 1).join('')];
                            const attached = Match.value({ lone, dynamic, empty: value === '' }).pipe(
                                Match.when({ lone: true }, Option.none<CommandWord>),
                                Match.when({ dynamic: true }, () => Option.some(new CommandWord({ field: spelled.field.drop(at + 2), exact: false, node: Option.none() }))),
                                Match.when({ empty: true }, Option.none<CommandWord>),
                                Match.orElse(() => Option.some(CommandWord.of(value))),
                            );
                            return { read: open(held, flag, `-${letter}`, spelled, attached), open: lone };
                        },
                    }),
            }),
        { read: state, open: true },
    );
    return dynamic && unbound ? doubt(read, spelled, `-${letters.join('')}`, Option.none()) : read;
};
const spell = (state: Reading, word: CommandWord): Reading => {
    const isLong = (name: string) => name.startsWith('--') || Option.exists(state.usage.flag(name), ({ spellings }) => spellings.includes(`-${name}`));
    const dynamic = Option.isNone(word.text);
    const longLead = Option.filter(Option.fromNullishOr(valued.exec(word.field.prefix)?.[0]), (opening) => dynamic && isLong(opening.slice(0, -1)));
    const shortLead = Option.filter(Option.some(word.field.prefix), (prefix) => dynamic && Option.isNone(longLead) && prefix.startsWith('-') && !prefix.startsWith('--') && prefix.length > 1);
    const written = Option.getOrElse(Option.firstSomeOf([word.text, longLead, shortLead]), () => '');
    const cut = written.indexOf('=');
    const name = cut === -1 ? written : written.slice(0, cut);
    const attached = Option.map(longLead, (opening) => new CommandWord({ field: word.field.drop(opening.length), exact: false, node: Option.none() })).pipe(Option.orElse(() => (cut === -1 ? Option.none() : Option.some(CommandWord.of(written.slice(cut + 1))))));
    return Match.value({ flagged: !state.ended && written.startsWith('-') && written.length > 1, closing: written === '--', long: isLong(name), shortDynamic: Option.isSome(shortLead) }).pipe(
        Match.when({ flagged: false }, () => place(state, word)),
        Match.when({ closing: true }, () => ({ ...state, ended: true, dashed: Option.some(state.operands.length) })),
        Match.when({ long: true }, () => Option.match(state.usage.flag(name), { onNone: () => doubt(state, word, name, attached), onSome: (flag) => open(state, flag, name, word, attached) })),
        Match.when({ shortDynamic: true }, () => uncluster(state, word, Array.fromIterable(written.slice(1)), true)),
        Match.orElse(() => Option.match(state.usage.flag(written), { onNone: () => uncluster(state, word, Array.fromIterable(written.slice(1)), false), onSome: (flag) => open(state, flag, written, word, Option.none()) })),
    );
};
const step = (state: Reading, word: CommandWord): Reading => (state.taking > 0 ? fill(state, word) : spell({ ...state, doubted: false, ambiguous: state.ambiguous || (state.doubted && !word.test(/^-/u)) }, word));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Arguments };
