import { Data, HashSet, Option, UndefinedOr } from 'effect';
import { Origin } from '#/evaluation/origin';

// --- [VALUES] --------------------------------------------------------------------------

const literal = HashSet.make(Origin.Literal());

// --- [TYPES] ---------------------------------------------------------------------------

type Binding = Data.TaggedEnum<{ Unset: object; Known: { readonly value: string }; Listed: { readonly items: readonly string[] }; Unknown: { readonly origins: HashSet.HashSet<Origin> } }>;
const { Unset, Known, Listed, Unknown, $is, $match } = Data.taggedEnum<Binding>();
const Binding = {
    Unset,
    Known,
    Listed,
    Unknown,
    unknown: Unknown({ origins: HashSet.empty() }),
    $is,
    $match,
    from: (text: Option.Option<string>, origins?: Iterable<Origin>): Binding =>
        Option.match(text, { onNone: () => UndefinedOr.match(origins, { onUndefined: () => Binding.unknown, onDefined: (given) => Binding.Unknown({ origins: HashSet.isHashSet(given) ? given : HashSet.fromIterable(given) }) }), onSome: (value) => Binding.Known({ value }) }),
    known: (held: Binding): Option.Option<string> => (held._tag === 'Known' ? Option.some(held.value) : Option.none()),
    origins: (held: Binding): HashSet.HashSet<Origin> => (held._tag === 'Unknown' ? held.origins : literal),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Binding };
