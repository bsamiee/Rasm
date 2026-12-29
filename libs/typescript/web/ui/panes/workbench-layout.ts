import { Array, Number, Order, Record, Schema, Struct } from 'effect';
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

const removeTab = (group: Group, tab: string): Group => {
    const { tabs, history, forward } = group;
    const index = tabs.findIndex(({ id }) => id === tab);
    const others = tabs.filter(({ id }) => id !== tab);
    const next = history.at(-1) === tab ? others.slice(Number.min(index, others.length - 1)).slice(0, 1) : [];
    return index === -1 ? group : normalizeGroup({ tabs: others, history: [...history, ...next.map(Struct.get('id'))], forward });
};

class WorkbenchLayout extends Schema.Class<WorkbenchLayout, { readonly WorkbenchLayout: unique symbol }>('WorkbenchLayout')({ tree: SplitTree, groups: Schema.Record(Schema.String, Group), active: Schema.NullOr(Schema.String), closedTabs: Schema.Array(Closed) }) {
    static readonly fromSizes = (sizes: Readonly<Record<string, number>>, fixedPanes: readonly string[] = []): WorkbenchLayout => {
        const panes = Struct.keys(sizes);
        const tabbedPanes = panes.filter((pane) => !fixedPanes.includes(pane));
        return WorkbenchLayout.make({ tree: SplitTree.fromSizes(Record.toEntries(sizes)), groups: Record.fromIterableWith(tabbedPanes, (pane) => [pane, { tabs: [], history: [], forward: [] }]), active: tabbedPanes[0] ?? panes[0] ?? null, closedTabs: [] });
    };

    static readonly restore = (previous: WorkbenchLayout, current: WorkbenchLayout): WorkbenchLayout => {
        const [firstPane] = Struct.keys(previous.groups);
        const owners = new Map(Record.toEntries(previous.groups).flatMap(([owner, group]) => group.tabs.map(({ id }) => [id, owner] as const)));
        const tabs = Record.toEntries(current.groups).flatMap(([pane, group]) => group.tabs.map((tab) => ({ tab, pane, isSelected: group.history.at(-1) === tab.id })));
        const tabOwners = tabs.flatMap(({ tab, pane, isSelected }) => {
            const currentPane = pane in previous.groups ? pane : firstPane;
            return Array.fromNullishOr(owners.get(tab.id) ?? currentPane).map((owner) => ({ tab, owner, isSelected }));
        });
        const indicesIn = (owner: string) => new Map(previous.groups[owner]?.tabs.map(({ id }, index) => [id, index]));
        const byOwner = Map.groupBy(tabOwners, Struct.get('owner'));
        const groups = Record.map(previous.groups, ({ history, forward }, owner) => {
            const indices = indicesIn(owner);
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

    owner(tab: string): string | undefined {
        return Struct.keys(this.groups).find((pane) => this.groups[pane]?.tabs.some(({ id }) => id === tab));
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
        const target = [...Array.fromNullishOr(pane), ...Array.fromNullishOr(this.active), ...Struct.keys(this.groups)].find((name) => name in this.groups);
        const group = target === undefined ? undefined : this.groups[target];
        const openTab = side === undefined ? [...(group?.tabs ?? []), ...this.tabs].find((tab) => tab.document === document) : undefined;
        const tab: Tab = { id: uniqueName(document, (id) => this.owner(id) !== undefined), document, kind };
        const insert = (name: string, current: Group) => {
            const preview = kind === 'preview' ? current.tabs.find((other) => other.kind === 'preview') : undefined;
            const layout = this.#withGroup(name, insertTab(preview === undefined ? current : removeTab(current, preview.id), tab)).reveal(name);
            return side === undefined ? layout : layout.moveTab(tab.id, { referencePane: name, side });
        };
        const layout = target === undefined || group === undefined ? this : insert(target, group);
        return openTab === undefined ? layout : this.selectTab(openTab.id);
    }

    selectTab(tab: string): WorkbenchLayout {
        const pane = this.owner(tab);
        const group = pane === undefined ? undefined : this.groups[pane];
        const isSelected = group?.history.at(-1) === tab;
        return pane === undefined || group === undefined ? this : this.#withGroup(pane, isSelected ? group : { ...group, history: [...group.history, tab], forward: [] }).reveal(pane);
    }

    closeTab(id: string, { limit = 10 }: { readonly limit?: number } = {}): WorkbenchLayout {
        const pane = this.owner(id);
        const group = pane === undefined ? undefined : this.groups[pane];
        const index = group?.tabs.findIndex((tab) => tab.id === id) ?? -1;
        const tab = group?.tabs[index];
        const canClose = tab !== undefined && tab.kind !== 'pinned';
        return pane === undefined || group === undefined || !canClose ? this : this.#with({ groups: { ...this.groups, [pane]: removeTab(group, id) }, closedTabs: Array.take([{ tab, pane, index }, ...this.closedTabs], limit) }).#normalize();
    }

    reopenTab(): WorkbenchLayout {
        const [latest, ...closedTabs] = this.closedTabs;
        const pane = [...Array.fromNullishOr(latest?.pane), ...Array.fromNullishOr(this.active), ...Struct.keys(this.groups)].find((name) => name in this.groups);
        const group = pane === undefined ? undefined : this.groups[pane];
        const canReopen = latest !== undefined && this.owner(latest.tab.id) === undefined;
        const next = pane === latest?.pane ? group?.tabs[latest?.index ?? -1]?.id : undefined;
        return !canReopen || pane === undefined || group === undefined ? this.#with({ closedTabs }) : this.#with({ groups: { ...this.groups, [pane]: insertTab(group, latest.tab, next) }, closedTabs }).reveal(pane);
    }

    setTabKind(id: string, kind: Tab['kind']): WorkbenchLayout {
        const pane = this.owner(id);
        const group = pane === undefined ? undefined : this.groups[pane];
        return pane === undefined || group === undefined ? this : this.#withGroup(pane, normalizeGroup({ ...group, tabs: group.tabs.map((tab) => (tab.id === id ? { ...tab, kind } : tab)) }));
    }

    moveTab(id: string, destination: { readonly pane: string; readonly before?: string } | { readonly referencePane: string; readonly side: typeof SplitTree.Side.Type }): WorkbenchLayout {
        const isSplit = 'referencePane' in destination;
        const source = this.owner(id);
        const sourceGroup = source === undefined ? undefined : this.groups[source];
        const tab = sourceGroup?.tabs.find((other) => other.id === id);
        const target = isSplit ? uniqueName(destination.referencePane, (name) => this.tree.panes.includes(name)) : destination.pane;
        const targetGroup = isSplit ? { tabs: [], history: [], forward: [] } : this.groups[target];
        const tree = isSplit ? this.tree.insert(target, destination) : this.tree;
        const isOnlyTab = isSplit && source === destination.referencePane && sourceGroup?.tabs.length === 1;
        const move = (from: string, fromGroup: Group, toGroup: Group, movedTab: Tab) => ({ ...this.groups, [from]: removeTab(fromGroup, id), [target]: insertTab(from === target ? fromGroup : toGroup, movedTab, isSplit ? undefined : destination.before) });
        return source === undefined || sourceGroup === undefined || targetGroup === undefined || tab === undefined || isOnlyTab
            ? this
            : this.#with({ tree, groups: move(source, sourceGroup, targetGroup, tab), active: target })
                  .#normalize()
                  .reveal(target);
    }

    navigate(offset: 1 | -1, pane: string | null = this.active): WorkbenchLayout {
        const group = pane === null ? undefined : this.groups[pane];
        const { history = [], forward = [] } = group ?? {};
        const next = offset === 1 ? { history: [...history, ...forward.slice(0, 1)], forward: forward.slice(1) } : { history: history.slice(0, -1), forward: [...history.slice(-1), ...forward] };
        const canNavigate = offset === 1 ? forward.length > 0 : history.length > 1;
        return pane === null || group === undefined || !canNavigate ? this : this.#withGroup(pane, { ...group, ...next }).reveal(pane);
    }

    filterDocuments(predicate: (document: string) => boolean): WorkbenchLayout {
        const groups = Record.map(this.groups, (group) => Array.reduce(group.tabs, group, (remaining, { id, document }) => (predicate(document) ? remaining : removeTab(remaining, id))));
        return this.#with({ groups, closedTabs: this.closedTabs.filter(({ tab }) => predicate(tab.document)) }).#normalize();
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WorkbenchLayout };
