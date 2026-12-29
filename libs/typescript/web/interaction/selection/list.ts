import { Array, Function, HashSet, Number, Option, Schema } from 'effect';
import { UiSchema } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

const Ids = Schema.HashSet(Schema.String);

const Row = Schema.Option(Schema.String);

const State = Schema.Struct({ selected: Ids, anchor: Row, lead: Row, focused: Row, baseline: Schema.Option(Ids) });

const Event = UiSchema.TaggedEnum({
    Replaced: { ids: Schema.Array(Schema.String) },
    Toggled: { ids: Schema.Array(Schema.String) },
    Extended: { id: Schema.String, isAdditive: Schema.Boolean, from: Schema.Literals(['anchor', 'focus']) },
    Focused: { id: Schema.String },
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
    readonly isLocked?: (id: string) => boolean;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const range = (ids: readonly string[], from: string, to: string): readonly string[] => {
    const start = ids.indexOf(from);
    const end = ids.indexOf(to);
    const between = start <= end ? ids.slice(start, end + 1) : ids.slice(end, start + 1).toReversed();
    return start === -1 || end === -1 ? [] : between;
};

const replacementFor = (previous: readonly string[], ids: ReadonlySet<string>, id: string): Option.Option<string> => {
    const index = previous.indexOf(id);
    const neighbors = index === -1 ? [] : [...previous.slice(index + 1), ...previous.slice(0, index).toReversed()];
    return Array.findFirst([id, ...neighbors], (other) => ids.has(other));
};

class ListSelection extends Schema.Class<ListSelection, { readonly ListSelection: unique symbol }>('ListSelection')(State) {
    static readonly Event = Event;

    static readonly empty = ListSelection.make({ selected: HashSet.empty(), anchor: Option.none(), lead: Option.none(), focused: Option.none(), baseline: Option.none() });

    transition(event: typeof Event.Type, { ids, limit = Infinity, required = false, exists = Function.constFalse, isLocked = Function.constFalse }: Rules): ListSelection {
        const { selected, anchor, lead, focused, baseline } = this;
        const initialSelection = Option.getOrElse(baseline, () => selected);
        const lockedSelection = () => HashSet.filter(initialSelection, isLocked);
        const addWithinLimit = (base: HashSet.HashSet<string>, added: readonly string[]) => HashSet.union(base, HashSet.fromIterable(added.filter((id) => !HashSet.has(base, id) && !isLocked(id)).slice(0, Number.max(0, limit - HashSet.size(base)))));
        const removeUnlocked = (base: HashSet.HashSet<string>, removed: readonly string[]) => HashSet.difference(base, HashSet.fromIterable(removed.filter((id) => !isLocked(id))));
        const settle = (next: Partial<typeof State.Type>): typeof State.Type => ({ selected, anchor, lead, focused: Option.none(), baseline: Option.none(), ...next });
        const replace = (replacement: readonly string[]) => {
            const last = Array.last(replacement);
            return settle({ selected: addWithinLimit(lockedSelection(), limit === 1 ? Option.toArray(last) : replacement), anchor: last, lead: Option.orElse(last, () => lead) });
        };
        const next = Event.match(event, {
            Replaced: ({ ids: replacement }) => replace(replacement),
            Toggled: ({ ids: scope }) => {
                const last = Array.last(scope);
                const remaining = removeUnlocked(selected, scope);
                const nextAnchor = Option.exists(anchor, (id) => scope.includes(id)) ? Array.findFirst(ids, (id) => HashSet.has(remaining, id)) : anchor;
                return scope.every((id) => HashSet.has(selected, id)) ? settle({ selected: remaining, anchor: nextAnchor, lead: last }) : settle({ selected: addWithinLimit(limit === 1 ? lockedSelection() : selected, scope), anchor: last, lead: last });
            },
            Extended: ({ id, isAdditive, from }) => {
                const startsAtFocus = from === 'focus' && Option.isSome(focused);
                const start = Option.firstSomeOf([startsAtFocus ? focused : anchor, lead]).pipe(
                    Option.filter((row) => ids.includes(row)),
                    Option.getOrElse(() => id),
                );
                const end = Option.getOrElse(lead, () => start);
                const last = startsAtFocus ? [] : range(ids, start, end);
                return limit === 1 ? replace([id]) : settle({ selected: addWithinLimit(isAdditive ? removeUnlocked(selected, last) : lockedSelection(), range(ids, start, id)), anchor: Option.some(start), lead: Option.some(id) });
            },
            Focused: ({ id }) => settle({ focused: Option.some(id) }),
            Covered: ({ ids: covered, combine }) => {
                const combineSelection = {
                    replace: () => addWithinLimit(lockedSelection(), covered),
                    add: () => addWithinLimit(initialSelection, covered),
                    invert: () =>
                        addWithinLimit(
                            removeUnlocked(initialSelection, covered),
                            covered.filter((id) => !HashSet.has(initialSelection, id)),
                        ),
                };
                return settle({ selected: combineSelection[combine](), anchor: Array.head(covered), lead: Array.last(covered), baseline: Option.some(initialSelection) });
            },
            Settled: () => settle({}),
            Restored: () => settle({ selected: initialSelection }),
            SelectedAll: () => settle(limit === 1 ? {} : { selected: addWithinLimit(selected, ids), anchor: Array.head(ids), lead: Array.last(ids) }),
            Reconciled: ({ previous }) => {
                const knownIds = new Set(ids);
                const replacementOf = Option.flatMap((id: string) => replacementFor(previous, knownIds, id));
                return settle({ selected: HashSet.filter(selected, (id) => knownIds.has(id) || exists(id)), anchor: replacementOf(anchor), lead: replacementOf(lead), focused: replacementOf(focused), baseline });
            },
        });
        const selectFallback = () => {
            const fallback = Array.findFirst([...Option.toArray(next.lead), ...Option.toArray(next.anchor), ...ids], (id) => !isLocked(id));
            return { ...next, selected: HashSet.fromIterable(Option.toArray(fallback)), anchor: fallback, lead: fallback };
        };
        return ListSelection.make(required && HashSet.isEmpty(next.selected) && !HashSet.isEmpty(selected) ? selectFallback() : next);
    }

    static readonly ofPress = (id: string, { shift, ctrl = false, meta = false, pointerType = '' }: { readonly shift: boolean; readonly ctrl?: boolean; readonly meta?: boolean; readonly pointerType?: string }, { behavior }: Pick<Rules, 'behavior'>): typeof Event.Type => {
        const isAdditive = behavior === 'toggle' || ctrl !== meta;
        const choose = isAdditive || pointerType === 'touch' || pointerType === '' ? Event.Toggled : Event.Replaced;
        return shift ? Event.Extended({ id, isAdditive, from: 'anchor' }) : choose({ ids: [id] });
    };

    static readonly ofMove = ({ id, shift, keepSelection }: { readonly id: string; readonly shift: boolean; readonly keepSelection: boolean }, { behavior }: Pick<Rules, 'behavior'>): typeof Event.Type => {
        const isAdditive = behavior === 'toggle' || keepSelection;
        const event = isAdditive ? Event.Focused({ id }) : Event.Replaced({ ids: [id] });
        return shift ? Event.Extended({ id, isAdditive, from: 'focus' }) : event;
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ListSelection };
