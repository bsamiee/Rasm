import { Array, HashSet, Number, Option, Schema } from 'effect';
import { UiSchema } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

const Ids = Schema.HashSet(Schema.String);

const State = Schema.Struct({ selected: Ids, anchor: Schema.Option(Schema.String), lead: Schema.Option(Schema.String), before: Schema.Option(Ids) });

const Action = UiSchema.TaggedEnum({
    Replaced: { ids: Schema.Array(Schema.String) },
    Toggled: { ids: Schema.Array(Schema.String) },
    Extended: { id: Schema.String },
    Covered: { ids: Schema.Array(Schema.String), combine: Schema.Literals(['replace', 'add', 'invert']) },
    Settled: {},
    Restored: {},
    All: {},
    Reconciled: {},
});

interface Rules {
    readonly ids: readonly string[];
    readonly mode: 'single' | 'multiple';
    readonly behavior: 'replace' | 'toggle';
    readonly limit?: number;
    readonly required?: boolean;
    readonly exists?: (id: string) => boolean;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const range = (ids: readonly string[], from: string, to: string): readonly string[] => {
    const start = ids.indexOf(from);
    const end = ids.indexOf(to);
    return start <= end ? ids.slice(start, end + 1) : ids.slice(end, start + 1).toReversed();
};

const marked = (selected: HashSet.HashSet<string>, last: Option.Option<string>) => State.make({ selected, anchor: last, lead: last, before: Option.none() });

const ListSelection = {
    State,
    Action,
    empty: marked(HashSet.empty(), Option.none()),
    apply: (state: typeof State.Type, action: typeof Action.Type, { ids, mode, limit = Infinity, required = false, exists = () => false }: Rules): typeof State.Type => {
        const room = mode === 'single' ? 1 : limit;
        const admit = (kept: HashSet.HashSet<string>, added: readonly string[]) => HashSet.union(kept, HashSet.fromIterable(added.filter((id) => !HashSet.has(kept, id)).slice(0, Number.max(0, room - HashSet.size(kept)))));
        const replace = (replacement: readonly string[]) => marked(admit(HashSet.empty(), room === 1 ? replacement.slice(-1) : replacement), Array.last(replacement));
        const next = Action.match(action, {
            Replaced: (replacement) => replace(replacement.ids),
            Toggled: ({ ids: scope }) => {
                const others = HashSet.difference(state.selected, HashSet.fromIterable(scope));
                return scope.every((id) => HashSet.has(state.selected, id)) ? { ...state, selected: others } : marked(admit(room === 1 ? HashSet.empty() : state.selected, scope), Array.last(scope));
            },
            Extended: ({ id }) => {
                const anchor = state.anchor.pipe(
                    Option.filter((from) => ids.includes(from)),
                    Option.getOrElse(() => id),
                );
                const last = Option.match(state.lead, { onNone: () => [], onSome: (lead) => (ids.includes(lead) ? range(ids, anchor, lead) : []) });
                return room === 1 ? replace([id]) : { ...marked(admit(HashSet.difference(state.selected, HashSet.fromIterable(last)), range(ids, anchor, id)), Option.some(anchor)), lead: Option.some(id) };
            },
            Covered: ({ ids: covered, combine }) => {
                const before = Option.getOrElse(state.before, () => state.selected);
                const [kept, added] = { replace: [HashSet.empty<string>(), covered] as const, add: [before, covered] as const, invert: [HashSet.difference(before, HashSet.fromIterable(covered)), covered.filter((id) => !HashSet.has(before, id))] as const }[combine];
                return { selected: admit(kept, added), anchor: Array.head(covered), lead: Array.last(covered), before: Option.some(before) };
            },
            Settled: () => ({ ...state, before: Option.none() }),
            Restored: () => ({ ...state, selected: Option.getOrElse(state.before, () => state.selected), before: Option.none() }),
            All: () => (room === 1 ? state : { ...state, selected: admit(state.selected, ids) }),
            Reconciled: () => {
                const listed = new Set(ids);
                const present = Option.filter<string>((id) => listed.has(id));
                return { ...state, selected: HashSet.filter(state.selected, (id) => listed.has(id) || exists(id)), anchor: present(state.anchor), lead: present(state.lead) };
            },
        });
        return required && HashSet.isEmpty(next.selected) && !HashSet.isEmpty(state.selected) ? state : next;
    },
    ofPress: (id: string, { shift, ctrl = false, meta = false, pointerType = '' }: { readonly shift: boolean; readonly ctrl?: boolean; readonly meta?: boolean; readonly pointerType?: string }, { behavior }: Pick<Rules, 'behavior'>): typeof Action.Type => {
        const alone = behavior === 'toggle' || ctrl !== meta || pointerType === 'touch' || pointerType === '' ? Action.Toggled({ ids: [id] }) : Action.Replaced({ ids: [id] });
        return shift ? Action.Extended({ id }) : alone;
    },
    ofMove: ({ id, shift, keep }: { readonly id: string; readonly shift: boolean; readonly keep: boolean }, { behavior }: Pick<Rules, 'behavior'>): typeof Action.Type => {
        const alone = behavior === 'replace' && !keep ? Action.Replaced({ ids: [id] }) : Action.Settled();
        return shift ? Action.Extended({ id }) : alone;
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ListSelection };
