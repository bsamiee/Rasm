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
    static readonly fromSizes = (sizes: Readonly<Record<string, number>>, fixed: readonly string[] = []): WorkbenchLayout => {
        const panes = Struct.keys(sizes);
        const tabbed = panes.filter((pane) => !fixed.includes(pane));
        return WorkbenchLayout.make({ tree: SplitTree.fromSizes(Record.toEntries(sizes)), groups: Record.fromIterableWith(tabbed, (pane) => [pane, { tabs: [], history: [], forward: [] }]), active: tabbed[0] ?? panes[0] ?? null, closedTabs: [] });
    };

    static readonly restored = (previous: WorkbenchLayout, current: WorkbenchLayout): WorkbenchLayout => {
        const [firstPane] = Struct.keys(previous.groups);
        const tabs = Record.toEntries(current.groups).flatMap(([pane, group]) => group.tabs.map((tab) => ({ tab, pane, isSelected: group.history.at(-1) === tab.id })));
        const tabOwners = tabs.flatMap(({ tab, pane, isSelected }) => {
            const currentPane = pane in previous.groups ? pane : firstPane;
            return Array.fromNullishOr(previous.owner(tab.id) ?? currentPane).map((owner) => ({ tab, owner, isSelected }));
        });
        const indicesIn = (owner: string) => new Map(previous.groups[owner]?.tabs.map(({ id }, index) => [id, index]));
        const groups = Record.map(previous.groups, ({ history, forward }, owner) => {
            const indices = indicesIn(owner);
            const paneTabs = tabOwners.filter((entry) => entry.owner === owner);
            const previousIndices = paneTabs.flatMap(({ tab }) => Array.fromNullishOr(indices.get(tab.id)));
            const isInOrder = previousIndices.every((index, position) => index > (previousIndices[position - 1] ?? -1));
            const sorted = isInOrder ? paneTabs : Array.sortWith(paneTabs, ({ tab }) => indices.get(tab.id) ?? Infinity, Order.Number);
            return normalizeGroup({ tabs: sorted.map(Struct.get('tab')), history: [...history, ...paneTabs.filter(Struct.get('isSelected')).map(({ tab }) => tab.id)], forward });
        });
        return WorkbenchLayout.make({ tree: previous.tree, groups, active: current.active !== null && previous.tree.panes.includes(current.active) ? current.active : previous.active, closedTabs: current.closedTabs }).#normalize();
    };

    #normalize(): WorkbenchLayout {
        const { tree, groups, active, closedTabs } = this;
        const tabbed = Struct.keys(groups);
        const occupied = tabbed.filter((pane) => (groups[pane]?.tabs.length ?? 0) > 0);
        const openPanes = new Set(occupied.length === 0 ? tabbed.slice(0, 1) : occupied);
        const openTree = tree.filter((pane) => !(pane in groups) || openPanes.has(pane));
        const { visible } = openTree;
        return WorkbenchLayout.make({ tree: openTree, groups: Record.filter(groups, (_, pane) => openPanes.has(pane) && openTree.panes.includes(pane)), active: active !== null && visible.includes(active) ? active : (visible.find((pane) => openPanes.has(pane)) ?? visible[0] ?? null), closedTabs });
    }

    #with(change: Partial<Pick<WorkbenchLayout, 'tree' | 'groups' | 'active' | 'closedTabs'>>): WorkbenchLayout {
        return WorkbenchLayout.make({ tree: this.tree, groups: this.groups, active: this.active, closedTabs: this.closedTabs, ...change });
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
        const rest = Array.sortWith(
            ranked.filter(({ id }) => !selectedTabs.includes(id)),
            Struct.get('rank'),
            Order.Number,
        );
        return new Set([...selectedTabs, ...rest.slice(0, limit).map(Struct.get('id'))]);
    }

    // --- [PANES]

    splitPane(pane: string, { beside, side, ratio }: Parameters<SplitTree['insert']>[1]): WorkbenchLayout {
        const tree = this.tree.insert(pane, { beside, side, ...(ratio !== undefined && { ratio }) });
        return tree === this.tree ? this : this.#with({ tree, active: pane });
    }

    removePane(pane: string): WorkbenchLayout {
        const { [pane]: _, ...groups } = this.groups;
        return this.#with({ tree: this.tree.filter((name) => name !== pane), groups }).#normalize();
    }

    movePane(pane: string, { beside, side }: { readonly beside: string; readonly side: typeof SplitTree.Side.Type | 'center' }): WorkbenchLayout {
        const { tree } = this;
        const canMove = pane !== beside && [pane, beside].every((name) => tree.panes.includes(name));
        const move = () => (side === 'center' ? tree.swap(pane, beside) : tree.filter((name) => name !== pane).insert(pane, { beside, side }));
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
        const tabbed = Struct.keys(this.groups);
        const target = tree.panes.find((pane) => pane in this.groups) ?? tabbed[0];
        const group = target === undefined ? undefined : this.groups[target];
        const removed = tabbed.filter((pane) => pane !== target && !tree.panes.includes(pane));
        const movedTabs = removed.flatMap((pane) => this.groups[pane]?.tabs ?? []);
        const remaining = Record.filter(this.groups, (_, pane) => !removed.includes(pane));
        const groups = target === undefined || group === undefined ? remaining : { ...remaining, [target]: normalizeGroup({ ...group, tabs: [...group.tabs, ...movedTabs] }) };
        const complete = target === undefined || tree.panes.includes(target) ? tree : tree.insert(target, { beside: tree.panes[0] ?? target, side: 'end' });
        return this.#with({ tree: complete, groups }).#normalize();
    }

    activate(pane: string): WorkbenchLayout {
        return pane === this.active || !this.tree.visible.includes(pane) ? this : this.#with({ active: pane });
    }

    // --- [TABS]

    open(document: string, { pane, kind = 'regular', beside }: { readonly pane?: string; readonly kind?: Tab['kind']; readonly beside?: typeof SplitTree.Side.Type } = {}): WorkbenchLayout {
        const target = [...Array.fromNullishOr(pane), ...Array.fromNullishOr(this.active), ...Struct.keys(this.groups)].find((name) => name in this.groups);
        const group = target === undefined ? undefined : this.groups[target];
        const openTab = beside === undefined ? [...(group?.tabs ?? []), ...this.tabs].find((tab) => tab.document === document) : undefined;
        const tab: Tab = { id: uniqueName(document, (id) => this.owner(id) !== undefined), document, kind };
        const insert = (name: string, current: Group) => {
            const preview = kind === 'preview' ? current.tabs.find((other) => other.kind === 'preview') : undefined;
            const layout = this.#withGroup(name, insertTab(preview === undefined ? current : removeTab(current, preview.id), tab)).reveal(name);
            return beside === undefined ? layout : layout.moveTab(tab.id, { beside: name, side: beside });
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

    moveTab(id: string, to: { readonly pane: string; readonly before?: string } | { readonly beside: string; readonly side: typeof SplitTree.Side.Type }): WorkbenchLayout {
        const isSplit = 'beside' in to;
        const source = this.owner(id);
        const sourceGroup = source === undefined ? undefined : this.groups[source];
        const tab = sourceGroup?.tabs.find((other) => other.id === id);
        const target = isSplit ? uniqueName(to.beside, (name) => this.tree.panes.includes(name)) : to.pane;
        const targetGroup = isSplit ? { tabs: [], history: [], forward: [] } : this.groups[target];
        const tree = isSplit ? this.tree.insert(target, to) : this.tree;
        const isOnlyTab = isSplit && source === to.beside && sourceGroup?.tabs.length === 1;
        const move = (from: string, fromGroup: Group, toGroup: Group, moved: Tab) => ({ ...this.groups, [from]: removeTab(fromGroup, id), [target]: insertTab(from === target ? fromGroup : toGroup, moved, isSplit ? undefined : to.before) });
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
