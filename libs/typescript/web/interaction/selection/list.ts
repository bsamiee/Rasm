import { Array, HashSet, Number, Option, Schema } from 'effect';
import { UiSchema } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

const Ids = Schema.HashSet(Schema.String);

const Row = Schema.Option(Schema.String);

const State = Schema.Struct({ selected: Ids, anchor: Row, lead: Row, passed: Row, baseline: Schema.Option(Ids) });

const Event = UiSchema.TaggedEnum({
    Replaced: { ids: Schema.Array(Schema.String) },
    Toggled: { ids: Schema.Array(Schema.String) },
    Extended: { id: Schema.String, adds: Schema.Boolean, from: Schema.Literals(['anchor', 'focus']) },
    Passed: { id: Schema.String },
    Covered: { ids: Schema.Array(Schema.String), combine: Schema.Literals(['replace', 'add', 'invert']) },
    Settled: {},
    Restored: {},
    SelectedAll: {},
    Reconciled: { previous: Schema.Array(Schema.String) },
});

interface Rules {
    readonly ids: readonly string[];
    readonly behavior: 'replace' | 'toggle';
    readonly limit?: number;
    readonly required?: boolean;
    readonly exists?: (id: string) => boolean;
    readonly locked?: (id: string) => boolean;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const range = (ids: readonly string[], from: string, to: string): readonly string[] => {
    const start = ids.indexOf(from);
    const end = ids.indexOf(to);
    const between = start <= end ? ids.slice(start, end + 1) : ids.slice(end, start + 1).toReversed();
    return start === -1 || end === -1 ? [] : between;
};

const heirOf = (previous: readonly string[], ids: ReadonlySet<string>, id: string): Option.Option<string> => {
    const at = previous.indexOf(id);
    const others = at === -1 ? [] : [...previous.slice(at + 1), ...previous.slice(0, at).toReversed()];
    return Array.findFirst([id, ...others], (other) => ids.has(other));
};

class ListSelection extends Schema.Class<ListSelection, { readonly ListSelection: unique symbol }>('ListSelection')(State) {
    static readonly Event = Event;

    static readonly empty = ListSelection.make({ selected: HashSet.empty(), anchor: Option.none(), lead: Option.none(), passed: Option.none(), baseline: Option.none() });

    transition(event: typeof Event.Type, { ids, limit = Infinity, required = false, exists = () => false, locked = () => false }: Rules): ListSelection {
        const { selected, anchor, lead, passed, baseline } = this;
        const began = Option.getOrElse(baseline, () => selected);
        const kept = HashSet.filter(began, locked);
        const addWithinLimit = (held: HashSet.HashSet<string>, added: readonly string[]) => HashSet.union(held, HashSet.fromIterable(added.filter((id) => !HashSet.has(held, id) && !locked(id)).slice(0, Number.max(0, limit - HashSet.size(held)))));
        const without = (held: HashSet.HashSet<string>, removed: readonly string[]) => HashSet.difference(held, HashSet.fromIterable(removed.filter((id) => !locked(id))));
        const settle = (next: Partial<typeof State.Type>): typeof State.Type => ({ selected, anchor, lead, passed: Option.none(), baseline: Option.none(), ...next });
        const replace = (replacement: readonly string[]) => settle({ selected: addWithinLimit(kept, limit === 1 ? replacement.slice(-1) : replacement), anchor: Array.last(replacement), lead: Option.orElse(Array.last(replacement), () => lead) });
        const next = Event.match(event, {
            Replaced: ({ ids: replacement }) => replace(replacement),
            Toggled: ({ ids: scope }) => {
                const last = Array.last(scope);
                const others = without(selected, scope);
                const left = Option.exists(anchor, (id) => scope.includes(id)) ? Array.findFirst(ids, (id) => HashSet.has(others, id)) : anchor;
                return scope.every((id) => HashSet.has(selected, id)) ? settle({ selected: others, anchor: left, lead: last }) : settle({ selected: addWithinLimit(limit === 1 ? kept : selected, scope), anchor: last, lead: last });
            },
            Extended: ({ id, adds, from }) => {
                const begins = from === 'focus' && Option.isSome(passed);
                const start = Option.firstSomeOf([begins ? passed : anchor, lead]).pipe(
                    Option.filter((row) => ids.includes(row)),
                    Option.getOrElse(() => id),
                );
                const end = Option.getOrElse(lead, () => start);
                const last = begins ? [] : range(ids, start, end);
                return limit === 1 ? replace([id]) : settle({ selected: addWithinLimit(adds ? without(selected, last) : kept, range(ids, start, id)), anchor: Option.some(start), lead: Option.some(id) });
            },
            Passed: ({ id }) => settle({ passed: Option.some(id) }),
            Covered: ({ ids: covered, combine }) => {
                const held = { replace: kept, add: began, invert: without(began, covered) }[combine];
                const added = combine === 'invert' ? covered.filter((id) => !HashSet.has(began, id)) : covered;
                return settle({ selected: addWithinLimit(held, added), anchor: Array.head(covered), lead: Array.last(covered), baseline: Option.some(began) });
            },
            Settled: () => settle({}),
            Restored: () => settle({ selected: began }),
            SelectedAll: () => settle(limit === 1 ? {} : { selected: addWithinLimit(selected, ids), anchor: Array.head(ids), lead: Array.last(ids) }),
            Reconciled: ({ previous }) => {
                const listed = new Set(ids);
                const heir = Option.flatMap((id: string) => heirOf(previous, listed, id));
                return settle({ selected: HashSet.filter(selected, (id) => listed.has(id) || exists(id)), anchor: heir(anchor), lead: heir(lead), passed: heir(passed), baseline });
            },
        });
        const fallback = Array.findFirst([...Option.toArray(next.lead), ...Option.toArray(next.anchor), ...ids], (id) => !locked(id));
        return ListSelection.make(required && HashSet.isEmpty(next.selected) && !HashSet.isEmpty(selected) ? { ...next, selected: fallback.pipe(Array.fromOption, HashSet.fromIterable), anchor: fallback, lead: fallback } : next);
    }

    static readonly ofPress = (id: string, { shift, ctrl = false, meta = false, pointerType = '' }: { readonly shift: boolean; readonly ctrl?: boolean; readonly meta?: boolean; readonly pointerType?: string }, { behavior }: Pick<Rules, 'behavior'>): typeof Event.Type => {
        const alone = behavior === 'toggle' || ctrl !== meta || pointerType === 'touch' || pointerType === '' ? Event.Toggled({ ids: [id] }) : Event.Replaced({ ids: [id] });
        return shift ? Event.Extended({ id, adds: behavior === 'toggle' || ctrl !== meta, from: 'anchor' }) : alone;
    };

    static readonly ofMove = ({ id, shift, keepSelection }: { readonly id: string; readonly shift: boolean; readonly keepSelection: boolean }, { behavior }: Pick<Rules, 'behavior'>): typeof Event.Type => {
        const alone = behavior === 'replace' && !keepSelection ? Event.Replaced({ ids: [id] }) : Event.Passed({ id });
        return shift ? Event.Extended({ id, adds: behavior === 'toggle' || keepSelection, from: 'focus' }) : alone;
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ListSelection };
