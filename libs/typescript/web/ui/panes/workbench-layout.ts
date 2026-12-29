import { Array, Option, Order, Record, Schema, Struct } from 'effect';
import { SplitTree } from '#/panes/split-tree';

// --- [TYPES] ---------------------------------------------------------------------------

const Tab = Schema.Struct({ id: Schema.String, document: Schema.String, kind: Schema.Literals(['regular', 'pinned', 'preview']) });

const Group = Schema.Struct({ tabs: Schema.Array(Tab), history: Schema.Array(Schema.String), forward: Schema.Array(Schema.String) });

const Closed = Schema.Struct({ tab: Tab, pane: Schema.String, index: Schema.Natural });

type Tab = typeof Tab.Type;

type Group = typeof Group.Type;

// --- [OPERATIONS] ----------------------------------------------------------------------

const uniqueName = (name: string, isUsed: (name: string) => boolean): string => {
    const search = (count: number): string => (isUsed(`${name} ${count}`) ? search(count + 1) : `${name} ${count}`);
    return isUsed(name) ? search(2) : name;
};

const normalizeGroup = ({ tabs, history, forward }: Group): Group => {
    const ids = new Set(tabs.map(Struct.get('id')));
    const openHistory = Array.dedupeAdjacent(history.filter((id) => ids.has(id)));
    const preview = tabs.findLast(({ kind }) => kind === 'preview')?.id;
    return { tabs: tabs.map((tab) => (tab.kind === 'preview' && tab.id !== preview ? { ...tab, kind: 'regular' } : tab)), history: openHistory.length === 0 ? tabs.slice(0, 1).map(Struct.get('id')) : openHistory, forward: forward.filter((id) => ids.has(id)) };
};

const insertTab = ({ tabs, history }: Group, tab: Tab, before?: string): Group => {
    const others = tabs.filter(({ id }) => id !== tab.id);
    const index = others.findIndex(({ id }) => id === before);
    return normalizeGroup({ tabs: others.toSpliced(index === -1 ? others.length : index, 0, tab), history: [...history, tab.id], forward: [] });
};

const removeTab = ({ tabs, history, forward }: Group, index: number): Group => {
    const id = tabs[index]?.id;
    const others = tabs.toSpliced(index, 1);
    const next = history.at(-1) === id ? (others[index] ?? others.at(-1)) : undefined;
    return normalizeGroup({ tabs: others, history: next === undefined ? history : [...history, next.id], forward });
};

class WorkbenchLayout extends Schema.Class<WorkbenchLayout, { readonly WorkbenchLayout: unique symbol }>('WorkbenchLayout')({ tree: SplitTree, groups: Schema.Record(Schema.String, Group), active: Schema.NullOr(Schema.String), closedTabs: Schema.Array(Closed) }) {
    static readonly fromSizes = (sizes: Readonly<Record<string, number>>, fixedPanes: readonly string[] = []): WorkbenchLayout => {
        const panes = Struct.keys(sizes);
        const tabbedPanes = panes.filter((pane) => !fixedPanes.includes(pane));
        return WorkbenchLayout.make({ tree: SplitTree.fromSizes(Record.toEntries(sizes)), groups: Struct.Record(tabbedPanes, { tabs: [], history: [], forward: [] }), active: tabbedPanes[0] ?? panes[0] ?? null, closedTabs: [] });
    };

    static readonly restore = (previous: WorkbenchLayout, current: WorkbenchLayout): WorkbenchLayout => {
        const [firstPane] = Struct.keys(previous.groups);
        const owners = new Map(Record.toEntries(previous.groups).flatMap(([owner, group]) => group.tabs.map(({ id }) => [id, owner] as const)));
        const assignments = Record.toEntries(current.groups).flatMap(([pane, { tabs, history }]) => tabs.map((tab) => ({ tab, owner: owners.get(tab.id) ?? (pane in previous.groups ? pane : firstPane), isSelected: history.at(-1) === tab.id })));
        const byOwner = Map.groupBy(assignments, Struct.get('owner'));
        const groups = Record.map(previous.groups, ({ tabs, history, forward }, owner) => {
            const indices = new Map(tabs.map(({ id }, index) => [id, index]));
            const paneTabs = byOwner.get(owner) ?? [];
            const previousIndices = paneTabs.flatMap(({ tab }) => Array.fromNullishOr(indices.get(tab.id)));
            const isInOrder = previousIndices.every((index, position) => index > (previousIndices[position - 1] ?? -1));
            const sortedTabs = isInOrder ? paneTabs : Array.sortWith(paneTabs, ({ tab }) => indices.get(tab.id) ?? Infinity, Order.Number);
            return normalizeGroup({ tabs: sortedTabs.map(Struct.get('tab')), history: [...history, ...paneTabs.filter(Struct.get('isSelected')).map(({ tab }) => tab.id)], forward });
        });
        return WorkbenchLayout.make({ tree: previous.tree, groups, active: current.active !== null && previous.tree.panes.includes(current.active) ? current.active : previous.active, closedTabs: current.closedTabs }).#normalize();
    };

    #normalize(): WorkbenchLayout {
        const { tree, groups, active, closedTabs } = this;
        const tabbedPanes = Struct.keys(groups);
        const occupiedPanes = tabbedPanes.filter((pane) => (groups[pane]?.tabs.length ?? 0) > 0);
        const openPanes = new Set(occupiedPanes.length === 0 ? tabbedPanes.slice(0, 1) : occupiedPanes);
        const openTree = tree.filter((pane) => !(pane in groups) || openPanes.has(pane));
        const panes = new Set(openTree.panes);
        const { visible } = openTree;
        return WorkbenchLayout.make({ tree: openTree, groups: Record.filter(groups, (_, pane) => openPanes.has(pane) && panes.has(pane)), active: active !== null && visible.includes(active) ? active : (visible.find((pane) => openPanes.has(pane)) ?? visible[0] ?? null), closedTabs });
    }

    #with(change: Partial<(typeof WorkbenchLayout)['~type.make.in']>): WorkbenchLayout {
        return WorkbenchLayout.make({ ...this, ...change });
    }

    #withGroup(pane: string, group: Group): WorkbenchLayout {
        return this.#with({ groups: { ...this.groups, [pane]: group } });
    }

    // --- [READING]

    get tabs(): readonly Tab[] {
        return Record.values(this.groups).flatMap(Struct.get('tabs'));
    }

    #locate(id: string) {
        return Array.findFirst(Record.toEntries(this.groups), ([pane, group]) => Array.findFirst(group.tabs, (tab, index) => (tab.id === id ? Option.some({ pane, group, tab, index }) : Option.none())));
    }

    #target(pane?: string) {
        return Array.findFirst([pane, this.active, ...Struct.keys(this.groups)], (name) => (name === null || name === undefined ? Option.none() : Option.map(Record.get(this.groups, name), (group) => ({ pane: name, group }))));
    }

    owner(tab: string): string | undefined {
        return Option.getOrUndefined(Option.map(this.#locate(tab), Struct.get('pane')));
    }

    selected(pane: string | null = this.active): Tab | undefined {
        const group = pane === null ? undefined : this.groups[pane];
        return group?.tabs.find(({ id }) => id === group.history.at(-1));
    }

    recentTabs(limit: number): ReadonlySet<string> {
        const selectedTabs = this.tree.visible.flatMap((pane) => Array.fromNullishOr(this.selected(pane)?.id));
        const ranked = Record.values(this.groups).flatMap(({ history }) => Array.dedupe(history.toReversed()).map((id, rank) => ({ id, rank })));
        const remainingPanes = Array.sortWith(
            ranked.filter(({ id }) => !selectedTabs.includes(id)),
            Struct.get('rank'),
            Order.Number,
        );
        return new Set([...selectedTabs, ...remainingPanes.slice(0, limit).map(Struct.get('id'))]);
    }

    // --- [PANES]

    splitPane(pane: string, placement: Parameters<SplitTree['insert']>[1]): WorkbenchLayout {
        const tree = this.tree.insert(pane, placement);
        return tree === this.tree ? this : this.#with({ tree, active: pane });
    }

    removePane(pane: string): WorkbenchLayout {
        const { [pane]: _, ...groups } = this.groups;
        return this.#with({ tree: this.tree.filter((name) => name !== pane), groups }).#normalize();
    }

    movePane(pane: string, { referencePane, side }: { readonly referencePane: string; readonly side: typeof SplitTree.Side.Type | 'center' }): WorkbenchLayout {
        const { tree } = this;
        const canMove = pane !== referencePane && [pane, referencePane].every((name) => tree.panes.includes(name));
        const move = () => (side === 'center' ? tree.swap(pane, referencePane) : tree.filter((name) => name !== pane).insert(pane, { referencePane, side }));
        return canMove ? this.#with({ tree: move().reveal(pane), active: pane }) : this;
    }

    resize(changes: readonly (typeof SplitTree.Change.Type)[]): WorkbenchLayout {
        return this.#with({ tree: this.tree.resize(changes) }).#normalize();
    }

    equalize(divider?: string): WorkbenchLayout {
        return this.#with({ tree: this.tree.equalize(divider) });
    }

    zoom(pane: string | null): WorkbenchLayout {
        return this.#with({ tree: this.tree.zoom(pane), active: pane ?? this.active });
    }

    reveal(pane: string): WorkbenchLayout {
        return this.tree.panes.includes(pane) ? this.#with({ tree: this.tree.reveal(pane), active: pane }) : this;
    }

    withTree(tree: SplitTree): WorkbenchLayout {
        const tabbedPanes = Struct.keys(this.groups);
        const target = tree.panes.find((pane) => pane in this.groups) ?? tabbedPanes[0];
        const group = target === undefined ? undefined : this.groups[target];
        const removedPanes = tabbedPanes.filter((pane) => pane !== target && !tree.panes.includes(pane));
        const movedTabs = removedPanes.flatMap((pane) => this.groups[pane]?.tabs ?? []);
        const remaining = Record.filter(this.groups, (_, pane) => !removedPanes.includes(pane));
        const groups = target === undefined || group === undefined ? remaining : { ...remaining, [target]: normalizeGroup({ ...group, tabs: [...group.tabs, ...movedTabs] }) };
        const complete = target === undefined || tree.panes.includes(target) ? tree : tree.insert(target, { referencePane: tree.panes[0] ?? target, side: 'end' });
        return this.#with({ tree: complete, groups }).#normalize();
    }

    activate(pane: string): WorkbenchLayout {
        return pane === this.active || !this.tree.visible.includes(pane) ? this : this.#with({ active: pane });
    }

    // --- [TABS]

    open(document: string, { pane, kind = 'regular', side }: { readonly pane?: string; readonly kind?: Tab['kind']; readonly side?: typeof SplitTree.Side.Type } = {}): WorkbenchLayout {
        return Option.match(this.#target(pane), {
            onNone: () => this,
            onSome: ({ pane: name, group }) => {
                const existing = (tab: Tab) => tab.document === document;
                const opened = side === undefined ? (group.tabs.find(existing) ?? this.tabs.find(existing)) : undefined;
                const insert = () => {
                    const tab = { id: uniqueName(document, (id) => this.owner(id) !== undefined), document, kind };
                    const preview = kind === 'preview' ? group.tabs.findIndex((other) => other.kind === 'preview') : -1;
                    const layout = this.#withGroup(name, insertTab(preview === -1 ? group : removeTab(group, preview), tab)).reveal(name);
                    return side === undefined ? layout : layout.moveTab(tab.id, { referencePane: name, side });
                };
                return opened === undefined ? insert() : this.selectTab(opened.id);
            },
        });
    }

    selectTab(id: string): WorkbenchLayout {
        return Option.match(this.#locate(id), { onNone: () => this, onSome: ({ pane, group }) => (group.history.at(-1) === id ? this : this.#withGroup(pane, { ...group, history: [...group.history, id], forward: [] })).reveal(pane) });
    }

    closeTab(id: string, { limit = 10 }: { readonly limit?: number } = {}): WorkbenchLayout {
        return Option.match(
            Option.filter(this.#locate(id), ({ tab }) => tab.kind !== 'pinned'),
            { onNone: () => this, onSome: ({ group, ...closed }) => this.#with({ groups: { ...this.groups, [closed.pane]: removeTab(group, closed.index) }, closedTabs: Array.take([closed, ...this.closedTabs], limit) }).#normalize() },
        );
    }

    reopenTab(): WorkbenchLayout {
        const [latest, ...closedTabs] = this.closedTabs;
        const layout = this.#with({ closedTabs });
        return latest === undefined || this.owner(latest.tab.id) !== undefined ? layout : Option.match(this.#target(latest.pane), { onNone: () => layout, onSome: ({ pane, group }) => layout.#withGroup(pane, insertTab(group, latest.tab, pane === latest.pane ? group.tabs[latest.index]?.id : undefined)).reveal(pane) });
    }

    setTabKind(id: string, kind: Tab['kind']): WorkbenchLayout {
        return Option.match(this.#locate(id), { onNone: () => this, onSome: ({ pane, group, index, tab }) => this.#withGroup(pane, normalizeGroup({ ...group, tabs: group.tabs.with(index, { ...tab, kind }) })) });
    }

    moveTab(id: string, destination: { readonly pane: string; readonly before?: string } | { readonly referencePane: string; readonly side: typeof SplitTree.Side.Type }): WorkbenchLayout {
        return Option.match(this.#locate(id), {
            onNone: () => this,
            onSome: ({ pane, group, tab, index }) => {
                const isSplit = 'referencePane' in destination;
                const target = isSplit ? uniqueName(destination.referencePane, (name) => this.tree.panes.includes(name)) : destination.pane;
                const targetGroup = isSplit ? { tabs: [], history: [], forward: [] } : this.groups[target];
                const tree = isSplit ? this.tree.insert(target, destination) : this.tree;
                const blocked = isSplit && (tree === this.tree || (pane === destination.referencePane && group.tabs.length === 1));
                return blocked || targetGroup === undefined
                    ? this
                    : this.#with({ tree, groups: { ...this.groups, [pane]: removeTab(group, index), [target]: insertTab(targetGroup, tab, isSplit ? undefined : destination.before) }, active: target })
                          .#normalize()
                          .reveal(target);
            },
        });
    }

    navigate(offset: 1 | -1, pane: string | null = this.active): WorkbenchLayout {
        const group = pane === null ? undefined : this.groups[pane];
        const { history = [], forward = [] } = group ?? {};
        const next = offset === 1 ? { history: [...history, ...forward.slice(0, 1)], forward: forward.slice(1) } : { history: history.slice(0, -1), forward: [...history.slice(-1), ...forward] };
        const canNavigate = offset === 1 ? forward.length > 0 : history.length > 1;
        return pane === null || group === undefined || !canNavigate ? this : this.#withGroup(pane, { ...group, ...next }).reveal(pane);
    }

    filterDocuments(predicate: (document: string) => boolean): WorkbenchLayout {
        const groups = Record.map(this.groups, (group) =>
            Array.reduce(group.tabs, group, (remaining, tab) =>
                predicate(tab.document)
                    ? remaining
                    : removeTab(
                          remaining,
                          remaining.tabs.findIndex(({ id }) => id === tab.id),
                      ),
            ),
        );
        return this.#with({ groups, closedTabs: this.closedTabs.filter(({ tab }) => predicate(tab.document)) }).#normalize();
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WorkbenchLayout };
