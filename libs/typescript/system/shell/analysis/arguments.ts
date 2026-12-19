import { Array, Data, Function, Match, Number, Option, Predicate, Record, Result, String, Struct } from 'effect';
import type { Word } from 'sh-syntax';
import { Binding } from '#/evaluation/binding';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Scope } from '#/evaluation/scope';
import { Usage } from '#/programs/usage';

// --- [TYPES] ---------------------------------------------------------------------------

type Flag = Usage['flags'][number];
type Slot = Usage['values'][string];
type WordInput = { readonly field: Field; readonly exact: boolean; readonly node: Option.Option<Word> };
type Argument = { readonly slot: Slot; readonly words: readonly CommandWord[] };
type Occurrence = Pick<FlagBinding, 'spelling' | 'spelled'> & { readonly attached: Option.Option<CommandWord> };
type Reading = Pick<Arguments, 'subcommands' | 'flags' | 'ambiguous'> & { readonly usage: Usage; readonly operands: readonly CommandWord[]; readonly dashed: Option.Option<number>; readonly ended: boolean; readonly doubted: boolean; readonly taking: number; readonly ends: readonly string[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const arities = { none: { attached: 0, following: 0 }, optional: { attached: 1, following: 0 }, one: { attached: 1, following: 1 }, rest: { attached: 1, following: globalThis.Number.POSITIVE_INFINITY } } as const;
const counts = { one: { least: 1, most: 1 }, optional: { least: 0, most: 1 }, rest: { least: 0, most: globalThis.Number.POSITIVE_INFINITY } } as const;
const effects = { reads: ['read', 'execute'], writes: ['write', 'create'], deletes: ['delete'] } as const;
const valued = /^--?[^\-=][^=]*=/v;

// --- [MODELS] --------------------------------------------------------------------------

class CommandWord extends Data.Class<WordInput> {
    static of(text: string): CommandWord {
        return new CommandWord({ field: Field.known(text), exact: true, node: Option.none() });
    }

    get text(): Option.Option<string> {
        return this.exact ? this.field.text : Option.none();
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

class FlagBinding extends Data.Class<{ readonly spellings: Flag['spellings']; readonly spelling: string; readonly spelled: CommandWord; readonly values: readonly CommandWord[]; readonly slot: Option.Option<Slot>; readonly depth: number }> {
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
            .reduce(
                (prior: Reading, word): Reading => {
                    const state = Struct.evolve(prior, { doubted: Function.constFalse, ambiguous: (ambiguous) => ambiguous || (prior.doubted && !word.test(/^-/v)) });
                    const isLong = (name: string) => name.startsWith('--') || Option.exists(state.usage.flag(name), ({ spellings }) => spellings.includes(`-${name}`));
                    const { text } = word;
                    const prefix = Option.isNone(text) ? word.field.prefix : '';
                    const longLead = Option.filter(Option.fromUndefinedOr(valued.exec(prefix)?.[0]), (opening) => isLong(opening.slice(0, -1)));
                    const shortLead = Option.liftPredicate(prefix, (held) => Option.isNone(longLead) && held.startsWith('-') && !held.startsWith('--') && held.length > 1);
                    const written = Option.getOrElse(Option.firstSomeOf([text, longLead, shortLead]), () => '');
                    const cut = written.indexOf('=');
                    const name = cut === -1 ? written : written.slice(0, cut);
                    const attached = Option.map(longLead, (opening) => new CommandWord({ field: word.field.drop(opening.length), exact: false, node: Option.none() })).pipe(Option.orElse(() => (cut === -1 ? Option.none() : Option.some(CommandWord.of(written.slice(cut + 1))))));
                    return Match.value({ taking: prior.taking > 0, flagged: !state.ended && written.startsWith('-') && written.length > 1, closing: written === '--', long: isLong(name), shortDynamic: Option.isSome(shortLead) }).pipe(
                        Match.when({ taking: true }, () =>
                            word.spells(...prior.ends)
                                ? { ...prior, taking: 0 }
                                : {
                                      ...prior,
                                      taking: prior.taking - 1,
                                      flags: Option.getOrElse(
                                          Array.modify(prior.flags, prior.flags.length - 1, (held) => new FlagBinding({ ...held, values: [...held.values, word] })),
                                          () => prior.flags,
                                      ),
                                  },
                        ),
                        Match.when({ flagged: false }, () =>
                            Option.match(Array.isReadonlyArrayEmpty(state.operands) && !state.ended ? Option.flatMap(text, (command) => state.usage.command(command)) : Option.none(), {
                                onNone: () => ({ ...state, operands: [...state.operands, word], ended: state.ended || !Option.getOrElse(state.usage.interspersed, () => true) }),
                                onSome: (child) => ({ ...state, usage: child, subcommands: [...state.subcommands, word] }),
                            }),
                        ),
                        Match.when({ closing: true }, () => ({ ...state, ended: true, dashed: Option.some(state.operands.length) })),
                        Match.when({ long: true }, () => Option.match(state.usage.flag(name), { onNone: () => doubt(state, { spelling: name, spelled: word, attached }), onSome: (flag) => open(state, flag, { spelling: name, spelled: word, attached }) })),
                        Match.when({ shortDynamic: true }, () => uncluster(state, word)),
                        Match.orElse(() => Option.match(state.usage.flag(written), { onNone: () => uncluster(state, word), onSome: (flag) => open(state, flag, { spelling: written, spelled: word, attached: Option.none() }) })),
                    );
                },
                { usage: Option.getOrElse(usage, () => Usage.blank), subcommands: [], flags: [], operands: [], dashed: Option.none(), ended: false, ambiguous: false, doubted: false, taking: 0, ends: [] },
            );
        const slots = Option.getOrElse(read.usage.operands, () => []).filter(meets(read.flags));
        const suffixes = Array.scanRight(slots, 0, (total, { count }) => total + counts[count].least);
        const [consumed, positional] = Array.mapAccum(slots, 0, (from, slot, at) => {
            const { least, most } = counts[slot.count];
            const remaining = read.operands.length - from - (suffixes[at + 1] ?? 0);
            const candidates = read.operands.slice(from, from + Number.clamp(remaining, { minimum: least, maximum: most }));
            const accepted = slot.roles.includes('assignment') ? Array.takeWhile(candidates, (word) => word.test(Scope.assignment)) : candidates;
            return [from + accepted.length, { slot, words: accepted }];
        });
        return new Arguments({ usage: Option.as(usage, read.usage), subcommands: read.subcommands, flags: read.flags, positional, extras: read.operands.slice(consumed), rest: Option.map(read.dashed, (at) => read.operands.slice(at)).pipe(Option.getOrElse(Array.empty<CommandWord>)), ambiguous: read.ambiguous, cwd });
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

    get effects(): Record.ReadonlyRecord<'reads' | 'writes' | 'deletes', readonly Field[]> {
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
                .flatMap(({ words }) => Array.filterMap(words, ({ text }) => Result.fromOption(text, Function.constVoid)))
                .filter(String.isNonEmpty)
                .map(RegExp.escape),
        ];
        const origin = Origin.Input();
        return this.collect('command').map(({ slot, words }) => {
            const sources = [...Option.toArray(slot.holes).map(({ source }) => source), ...named];
            const pattern = Array.isReadonlyArrayEmpty(sources) ? Option.none() : Option.some(new RegExp(sources.map((source) => `(?:${source})`).join('|'), 'gu'));
            const expanded = words.map((word) => {
                const pieces = Option.match(word.text, { onNone: () => word.field.pieces, onSome: (text) => Field.known(text).pieces });
                const found = pieces.map((piece) => (piece._tag === 'Text' ? Option.match(pattern, { onNone: Array.empty<RegExpExecArray>, onSome: (regex) => piece.text.matchAll(regex).toArray() }) : []));
                const hits = found.flat();
                return {
                    word: Array.isReadonlyArrayEmpty(hits)
                        ? word
                        : new CommandWord({
                              field: new Field({ pieces: Array.zip(pieces, found).flatMap(([piece, matched]) => (piece._tag === 'Text' && Array.isReadonlyArrayNonEmpty(matched) ? Field.substitute(piece.text, matched, origin).pieces : [piece])), matching: Option.none() }),
                              exact: word.exact,
                              node: word.node,
                          }),
                    fed: hits.some(({ groups }) => groups?.['literal'] === undefined),
                };
            });
            const filled = expanded.map(({ word }) => word);
            const fed = expanded.some((item) => item.fed);
            return fed || !slot.appends ? filled : [...filled, new CommandWord({ field: Field.unknown(origin), exact: false, node: Option.none() })];
        });
    }

    get scripts(): readonly { readonly text: Option.Option<string>; readonly shell: boolean; readonly zero: Option.Option<CommandWord>; readonly operands: readonly CommandWord[] }[] {
        return this.collect('script', 'shell').map(({ slot, words }) => {
            const shell = slot.roles.includes('shell');
            const after = this.follow(slot);
            return { text: Option.map(Option.all(words.map(({ text }) => text)), Array.join(' ')), shell, zero: shell ? Array.head(after) : Option.none(), operands: shell ? after.slice(1) : [] };
        });
    }

    get files(): readonly { readonly path: Field; readonly shell: boolean; readonly zero: Option.Option<CommandWord>; readonly operands: readonly CommandWord[] }[] {
        const shell = Option.exists(this.usage, ({ operands, values, input }) => [...Option.getOrElse(operands, Array.empty), ...Record.values(values), ...Option.toArray(input)].some(({ roles }) => roles.includes('shell')));
        return this.collect('execute').map(({ slot, words }) => ({ path: Array.headNonEmpty(words).field.resolve(this.cwd), shell, zero: Option.some(Array.headNonEmpty(words)), operands: [...Array.tailNonEmpty(words), ...this.follow(slot)] }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toWord = (input: WordInput): CommandWord => (input instanceof CommandWord ? input : new CommandWord(input));
const meets = (flags: Arguments['flags']) => {
    const spelled = (names: readonly string[]) => flags.some((bound) => bound.spells(...names));
    return (slot: Slot) => (Array.isReadonlyArrayEmpty(slot.when) || spelled(slot.when)) && !spelled(slot.unless);
};
const gather = Function.memoize((held: Arguments): readonly Argument[] => [...held.positional, ...held.flags.flatMap((bound) => Option.match(bound.slot, { onNone: Array.empty<Argument>, onSome: (slot) => [{ slot, words: bound.values }] }))]);
const touch = Function.memoize((held: Arguments) =>
    Record.map(effects, (roles) =>
        held
            .collect(...roles)
            .flatMap(({ slot, words }) => Array.cartesian([slot], words))
            .flatMap(([slot, word]) => {
                const field = word.field.resolve(held.cwd);
                return [field, ...Option.toArray(slot.tree ? field.subtree : Option.none())];
            }),
    ),
);
const open = (state: Reading, flag: Flag, { spelling, spelled, attached }: Occurrence): Reading => {
    const values = attached.pipe(Option.toArray, Array.take(arities[flag.arity].attached));
    const slot = state.usage.value(flag);
    const ends = Option.match(slot, { onNone: () => [], onSome: (held) => held.ends });
    return { ...state, flags: [...state.flags, new FlagBinding({ spellings: flag.spellings, spelling, spelled, values, slot, depth: state.subcommands.length })], taking: arities[flag.arity].following - values.length, ends };
};
const doubt = (state: Reading, occurrence: Occurrence): Reading => ({ ...open(state, { spellings: Array.of(occurrence.spelling), arity: 'optional' }, occurrence), doubted: Option.isNone(occurrence.attached) });
const uncluster = (state: Reading, spelled: CommandWord): Reading => {
    const dynamic = Option.isNone(spelled.text);
    const letters = Array.fromIterable(Option.getOrElse(spelled.text, () => spelled.field.prefix).slice(1));
    const cluster = letters.reduce(
        (reached, letter, at) =>
            reached.open
                ? Option.match(reached.read.usage.flag(`-${letter}`), {
                      onNone: () => ({ read: doubt(reached.read, { spelling: `-${letters.slice(at).join('')}`, spelled, attached: Option.none() }), open: false }),
                      onSome: (flag) => {
                          const lone = arities[flag.arity].attached === 0;
                          const value = letters.slice(at + 1).join('');
                          const attached = Match.value({ lone, dynamic, empty: value === '' }).pipe(
                              Match.when({ lone: true }, Option.none<CommandWord>),
                              Match.when({ dynamic: true }, () => Option.some(new CommandWord({ field: spelled.field.drop(at + 2), exact: false, node: Option.none() }))),
                              Match.when({ empty: true }, Option.none<CommandWord>),
                              Match.orElse(() => Option.some(CommandWord.of(value))),
                          );
                          return { read: open(reached.read, flag, { spelling: `-${letter}`, spelled, attached }), open: lone };
                      },
                  })
                : reached,
        { read: state, open: true },
    );
    return dynamic && cluster.open ? doubt(cluster.read, { spelling: `-${letters.join('')}`, spelled, attached: Option.none() }) : cluster.read;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Arguments };
