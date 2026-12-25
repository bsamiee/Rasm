import { Panes } from '@rasm/web-interaction/panes';
import { Array, Data, Equal, Number, Option, Order, Record, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Side = Schema.Literals(['start', 'end', 'top', 'bottom']);

const Branch = Schema.Literals(['first', 'second']);

const Limit = Schema.Struct({ minimum: Schema.optionalKey(Schema.Finite), maximum: Schema.optionalKey(Schema.Finite), collapsible: Schema.optionalKey(Schema.Boolean), priority: Schema.optionalKey(Schema.Finite) });

const Change = Schema.Struct({ divider: Schema.String, ratio: Schema.optionalKey(Schema.Finite), extent: Schema.optionalKey(Schema.Finite), collapsed: Schema.optionalKey(Branch) });

type Node = Data.TaggedEnum<{ Pane: { readonly pane: string }; Split: { readonly axis: 'inline' | 'block'; readonly ratio: number; readonly extent?: number; readonly collapsed?: typeof Branch.Type; readonly first: Node; readonly second: Node } }>;

type Split = Data.TaggedEnum.Value<Node, 'Split'>;

const PaneNode = Schema.TaggedStruct('Pane', { pane: Schema.String });

const SplitNode: Schema.Codec<Split> = Schema.TaggedStruct('Split', {
    axis: Schema.Literals(['inline', 'block']),
    ratio: Schema.Finite,
    extent: Schema.optionalKey(Schema.Finite),
    collapsed: Schema.optionalKey(Branch),
    first: Schema.suspend((): Schema.Codec<Node> => Node),
    second: Schema.suspend((): Schema.Codec<Node> => Node),
});

const Node: Schema.Codec<Node> = Schema.Union([PaneNode, SplitNode]);

type Frame = Readonly<Record<'x' | 'y' | 'width' | 'height', number>>;

interface Range {
    readonly minimum: number;
    readonly maximum: number;
}

interface Row {
    readonly axis: Split['axis'];
    readonly members: readonly { readonly panes: readonly string[]; readonly size: number; readonly limits: Range & { readonly collapsedSize?: number } }[];
    readonly splits: readonly { readonly divider: string; readonly first: number; readonly index: number; readonly last: number; readonly frame: Frame; readonly collapsed: typeof Branch.Type | undefined }[];
}

interface Placement {
    readonly frames: readonly (readonly [pane: string, frame: Frame])[];
    readonly rows: readonly Row[];
    readonly openRow: Row | undefined;
}

interface Plan {
    readonly panes: readonly string[];
    readonly limits: Readonly<Record<'width' | 'height', Range>>;
    readonly crossLimits: Readonly<Record<'width' | 'height', Range>>;
    readonly priority: number;
    readonly collapsible: boolean;
    readonly place: (frame: Frame) => Placement;
}

// --- [VALUES] --------------------------------------------------------------------------

const dimensions = { inline: { position: 'x', size: 'width', crossSize: 'height' }, block: { position: 'y', size: 'height', crossSize: 'width' } } as const;

const sides = {
    start: { axis: 'inline', isBefore: true, cross: ['y', 'height'], gap: (origin: Frame, other: Frame) => origin.x - (other.x + other.width) },
    end: { axis: 'inline', isBefore: false, cross: ['y', 'height'], gap: (origin: Frame, other: Frame) => other.x - (origin.x + origin.width) },
    top: { axis: 'block', isBefore: true, cross: ['x', 'width'], gap: (origin: Frame, other: Frame) => origin.y - (other.y + other.height) },
    bottom: { axis: 'block', isBefore: false, cross: ['x', 'width'], gap: (origin: Frame, other: Frame) => other.y - (origin.y + origin.height) },
} as const satisfies Record<typeof Side.Type, unknown>;

const unlimitedRange: Range = { minimum: 0, maximum: Infinity };

const zero: Range = { minimum: 0, maximum: 0 };

const emptyPlacement: Placement = { frames: [], rows: [], openRow: undefined };

// --- [OPERATIONS] ----------------------------------------------------------------------

const createPane = (pane: string): Node => ({ _tag: 'Pane', pane });

const clampRatio = (ratio: number): number => Number.clamp(ratio, { minimum: globalThis.Number.EPSILON, maximum: 1 - globalThis.Number.EPSILON });

const fold = <B>(node: Node, onPane: (pane: string) => B, onSplit: (split: Split, first: B, second: B) => B): B => (node._tag === 'Pane' ? onPane(node.pane) : onSplit(node, fold(node.first, onPane, onSplit), fold(node.second, onPane, onSplit)));

const listPanes = (node: Node): readonly string[] =>
    fold<readonly string[]>(
        node,
        (pane) => [pane],
        (_, first, second) => [...first, ...second],
    );

const getDivider = ({ second }: Split): string => listPanes(second)[0] ?? '';

const rebuildSplit =
    (change: (split: Split) => { readonly ratio?: number; readonly extent?: number | undefined; readonly collapsed?: typeof Branch.Type | undefined } = () => ({})) =>
    (split: Split, first: Node | null, second: Node | null): Node | null => {
        const branches = first === null || second === null ? undefined : { first, second };
        const { ratio, extent, collapsed } = { ...split, ...change({ ...split, ...branches }) };
        const canCollapse = collapsed !== undefined && branches?.[collapsed]._tag === 'Pane';
        return branches === undefined ? (first ?? second) : { _tag: 'Split', axis: split.axis, ratio: clampRatio(ratio), ...(extent !== undefined && { extent }), ...(canCollapse && { collapsed }), ...branches };
    };

const clampSize = (size: number, { minimum, maximum }: Range, available: number): number => Number.clamp(size, minimum <= maximum ? { minimum, maximum } : { minimum: 0, maximum: available });

const preferredSize = ({ ratio, extent }: Split, available: number, priority: number): number => {
    const previousExtent = priority === 0 ? available : (extent ?? available);
    return priority < 0 ? available - (1 - ratio) * previousExtent : ratio * previousExtent;
};

const byPosition = (coordinate: 'x' | 'y') => Order.mapInput(Order.Number, ({ frame }: { readonly frame: Frame }) => frame[coordinate]);

const byDistance = Order.Struct({ misalignment: Order.Number, distance: Order.Number, offset: Order.Number });

const planPane =
    (limits: Readonly<Record<string, typeof Limit.Type>>) =>
    (pane: string): Plan => {
        const { minimum = 0, maximum = Infinity, collapsible = false, priority = 0 } = limits[pane] ?? {};
        const range = { minimum, maximum };
        return { panes: [pane], limits: { width: range, height: range }, crossLimits: { width: unlimitedRange, height: unlimitedRange }, priority, collapsible, place: (frame) => ({ ...emptyPlacement, frames: [[pane, frame]] }) };
    };

const planSplit =
    (thickness: number) =>
    (split: Split, first: Plan, second: Plan): Plan => {
        const { axis, collapsed } = split;
        const { position, size, crossSize } = dimensions[axis];
        const getLimits = (plan: Plan, branch: typeof Branch.Type) => (collapsed === branch ? { main: zero, cross: unlimitedRange } : { main: plan.limits[size], cross: plan.crossLimits[crossSize] });
        const firstLimits = getLimits(first, 'first');
        const secondLimits = getLimits(second, 'second');
        const mainRange = { minimum: firstLimits.main.minimum + thickness + secondLimits.main.minimum, maximum: firstLimits.main.maximum + thickness + secondLimits.main.maximum };
        const crossRange = { minimum: Number.max(firstLimits.cross.minimum, secondLimits.cross.minimum), maximum: Number.min(firstLimits.cross.maximum, secondLimits.cross.maximum) };
        const limits = axis === 'inline' ? { width: mainRange, height: crossRange } : { width: crossRange, height: mainRange };
        const place = (frame: Frame): Placement => {
            const available = Number.max(0, frame[size] - thickness);
            const range = { minimum: Number.max(first.limits[size].minimum, available - second.limits[size].maximum), maximum: Number.min(first.limits[size].maximum, available - second.limits[size].minimum) };
            const firstSize = { first: 0, second: available, open: clampSize(preferredSize(split, available, first.priority - second.priority), range, available) }[collapsed ?? 'open'];
            const firstPlacement = first.place({ ...frame, [size]: firstSize });
            const secondPlacement = second.place({ ...frame, [position]: frame[position] + firstSize + thickness, [size]: available - firstSize });
            const getRow = (plan: Plan, { openRow }: Placement, memberSize: number): Row => {
                const { minimum, maximum } = plan.limits[size];
                const member = { panes: plan.panes, size: memberSize, limits: { minimum, maximum: Number.min(maximum, available), ...(plan.collapsible && { collapsedSize: 0 }) } };
                return openRow?.axis === axis ? openRow : { axis, splits: [], members: [member] };
            };
            const firstRow = getRow(first, firstPlacement, firstSize);
            const secondRow = getRow(second, secondPlacement, available - firstSize);
            const count = firstRow.members.length;
            const ownSplit = { divider: getDivider(split), first: 0, index: count - 1, last: count + secondRow.members.length - 1, frame: { ...frame, [position]: frame[position] + firstSize, [size]: thickness }, collapsed };
            const secondSplits = secondRow.splits.map((entry) => ({ ...entry, first: entry.first + count, index: entry.index + count, last: entry.last + count }));
            const crossRows = [firstPlacement.openRow, secondPlacement.openRow].flatMap((row) => (row === undefined || row.axis === axis ? [] : [row]));
            return { frames: [...firstPlacement.frames, ...secondPlacement.frames], rows: [...firstPlacement.rows, ...secondPlacement.rows, ...crossRows], openRow: { axis, members: [...firstRow.members, ...secondRow.members], splits: [...firstRow.splits, ownSplit, ...secondSplits] } };
        };
        return { panes: [...first.panes, ...second.panes], limits, crossLimits: limits, priority: 0, collapsible: false, place };
    };

class Arrangement extends Data.Class<{ readonly frames: ReadonlyMap<string, Frame>; readonly rows: readonly Row[]; readonly thickness: number }> {
    get dividers() {
        const dividers = this.rows.flatMap(({ axis, members, splits }) => {
            const total = Number.max(1, Number.sumAll(members.map(Struct.get('size'))));
            const toPercent = (size: number) => (size / total) * 100;
            const row = Panes.make({ sizes: members.map(({ size }) => toPercent(size)), panes: members.map(({ limits: { minimum, maximum, ...collapsing } }) => ({ minimum: toPercent(minimum), maximum: toPercent(maximum), ...collapsing })) });
            return splits.map(({ divider, frame, collapsed }, index) => {
                const { minimum, maximum } = row.limits(index);
                return { divider, axis, frame, collapsed, panes: { first: members[index]?.panes ?? [], second: members[index + 1]?.panes ?? [] }, aria: { 'aria-valuenow': `${Math.round(row.sizes[index] ?? 0)}`, 'aria-valuemin': `${Math.round(minimum)}`, 'aria-valuemax': `${Math.round(maximum)}` } };
            });
        });
        return dividers.toSorted(Order.combine(byPosition('y'), byPosition('x')));
    }

    #find(divider: string) {
        return Array.findFirst(this.rows, ({ splits }) => splits.some((split) => split.divider === divider)).pipe(Option.map((row) => ({ ...row, index: row.splits.findIndex((split) => split.divider === divider) })));
    }

    // --- [RESIZING]

    drag(divider: string, delta: number): readonly (typeof Change.Type)[] {
        return Option.match(this.#find(divider), {
            onNone: () => [],
            onSome: ({ members, splits, index: position }) => {
                const sizes = members.map(Struct.get('size'));
                const resizedPanes = Panes.make({ sizes, panes: members.map(Struct.get('limits')) }).resize(position, delta).sizes;
                const getLength = (first: number, last: number) => Number.sumAll(resizedPanes.slice(first, last + 1)) + (last - first) * this.thickness;
                const isCollapsed = (first: number, last: number) => first === last && members[first]?.limits.collapsedSize === resizedPanes[first];
                return splits
                    .filter(({ first, last }) => resizedPanes.slice(first, last + 1).some((size, offset) => size !== sizes[first + offset]))
                    .map(({ divider: name, first, index, last }) => {
                        const firstLength = getLength(first, index);
                        const extent = firstLength + getLength(index + 1, last);
                        const branches = [...(isCollapsed(first, index) ? (['first'] as const) : []), ...(isCollapsed(index + 1, last) ? (['second'] as const) : [])];
                        return Array.match(branches, { onEmpty: () => ({ divider: name, ratio: firstLength / extent, extent }), onNonEmpty: ([collapsed]) => ({ divider: name, collapsed }) });
                    });
            },
        });
    }

    toggle(divider: string): readonly (typeof Change.Type)[] {
        return Option.match(this.#find(divider), {
            onNone: () => [],
            onSome: ({ members, splits, index: position }) => {
                const canCollapse = (first: number, last: number) => first === last && members[first]?.limits.collapsedSize !== undefined;
                return splits.slice(position, position + 1).flatMap(({ first, index, last, collapsed }): readonly (typeof Change.Type)[] => {
                    const branches = [...(canCollapse(first, index) ? (['first'] as const) : []), ...(canCollapse(index + 1, last) ? (['second'] as const) : [])];
                    return collapsed === undefined ? branches.slice(0, 1).map((branch) => ({ divider, collapsed: branch })) : [{ divider }];
                });
            },
        });
    }

    step(divider: string, fraction: number): readonly (typeof Change.Type)[] {
        return Option.match(this.#find(divider), {
            onNone: () => [],
            onSome: ({ members, splits, index }) => {
                const extent = Number.sumAll(members.map(Struct.get('size')));
                const isExpanding = splits[index]?.collapsed === (fraction > 0 ? 'first' : 'second');
                return isExpanding ? this.toggle(divider) : this.drag(divider, Math.sign(fraction) * Number.max(1, Math.abs(fraction) * extent));
            },
        });
    }

    resizeToward(pane: string, side: typeof Side.Type, delta: number): readonly (typeof Change.Type)[] {
        const { axis, isBefore } = sides[side];
        const split = Array.findFirst(this.rows, (row) => (row.axis === axis ? Option.fromUndefinedOr(row.splits[row.members.findIndex(({ panes }) => panes.includes(pane)) - (isBefore ? 1 : 0)]) : Option.none()));
        return Option.match(split, { onNone: () => [], onSome: ({ divider }) => this.drag(divider, isBefore ? -delta : delta) });
    }

    // --- [GEOMETRY]

    neighbor(pane: string, side: typeof Side.Type): Option.Option<string> {
        const { cross, gap } = sides[side];
        const [coordinate, size] = cross;
        const isEmpty = ({ width, height }: Frame) => width <= 0 || height <= 0;
        const nearest = (origin: Frame) => {
            const tolerance = Number.max(1, Number.max(origin.x + origin.width, origin.y + origin.height)) * globalThis.Number.EPSILON * 4;
            const candidates = [...this.frames].flatMap(([id, frame]) => {
                const distance = gap(origin, frame) - this.thickness;
                const isAligned = Number.min(frame[coordinate] + frame[size], origin[coordinate] + origin[size]) > Number.max(frame[coordinate], origin[coordinate]);
                const offset = Math.abs(frame[coordinate] + frame[size] / 2 - origin[coordinate] - origin[size] / 2);
                return id === pane || isEmpty(frame) || distance < -tolerance ? [] : [{ id, misalignment: isAligned ? 0 : 1, distance: distance <= tolerance ? 0 : distance, offset }];
            });
            return Array.match(candidates, { onEmpty: () => Option.none(), onNonEmpty: (panes) => Option.some(Array.min(panes, byDistance).id) });
        };
        return Option.fromUndefinedOr(this.frames.get(pane)).pipe(
            Option.filter((origin) => !isEmpty(origin)),
            Option.flatMap(nearest),
        );
    }
}

class SplitTree extends Schema.Class<SplitTree, { readonly SplitTree: unique symbol }>('SplitTree')(
    Schema.Struct({ root: Schema.NullOr(Node), zoomedPane: Schema.NullOr(Schema.String) }).check(Schema.makeFilter(({ root }) => root === null || new Set(listPanes(root)).size === listPanes(root).length || 'each pane once')),
) {
    static readonly Side = Side;
    static readonly Limit = Limit;
    static readonly Change = Change;

    static readonly fromSizes = (sizes: readonly (readonly [pane: string, size: number])[], axis: Split['axis'] = 'inline'): SplitTree => {
        const root = Array.reduceRight(sizes, { node: null, total: 0 }, (rest: { readonly node: Node | null; readonly total: number }, [pane, size]) => {
            const total = rest.total + size;
            return { total, node: rest.node === null ? createPane(pane) : rebuildSplit()({ _tag: 'Split', axis, ratio: size / total, first: createPane(pane), second: rest.node }, createPane(pane), rest.node) };
        });
        return SplitTree.make({ root: root.node, zoomedPane: null });
    };

    get panes(): readonly string[] {
        return this.root === null ? [] : listPanes(this.root);
    }

    get visible(): readonly string[] {
        const isOpen = (collapsed: Split['collapsed'], branch: typeof Branch.Type) => collapsed !== branch;
        const expanded = this.root === null ? [] : fold<readonly string[]>(this.root, Array.of, ({ collapsed }, first, second) => [...(isOpen(collapsed, 'first') ? first : []), ...(isOpen(collapsed, 'second') ? second : [])]);
        return this.zoomedPane === null ? expanded : [this.zoomedPane];
    }

    get sizes(): Readonly<Record<string, number>> {
        const scale = (sizes: readonly (readonly [string, number])[], factor: number) => sizes.map(([pane, size]) => [pane, size * factor] as const);
        const getSizes = (root: Node) =>
            fold<readonly (readonly [string, number])[]>(
                root,
                (pane) => [[pane, 1]],
                ({ ratio, collapsed }, first, second) => [...scale(first, { first: 0, second: 1, open: ratio }[collapsed ?? 'open']), ...scale(second, { first: 1, second: 0, open: 1 - ratio }[collapsed ?? 'open'])],
            );
        return this.root === null ? {} : Object.fromEntries(getSizes(this.root));
    }

    hasSameLayout(other: SplitTree): boolean {
        const shape = ({ root }: SplitTree) => (root === null ? null : fold<Node>(root, createPane, ({ axis }, first, second) => ({ _tag: 'Split', axis, ratio: 1, first, second })));
        return this.zoomedPane === other.zoomedPane && Equal.equals(shape(this), shape(other));
    }

    arrange({ width, height, divider = 0, limits = {} }: { readonly width: number; readonly height: number; readonly divider?: number; readonly limits?: Readonly<Record<string, typeof Limit.Type>> }): Arrangement {
        const plan = this.root === null ? undefined : fold<Plan>(this.root, planPane(limits), planSplit(divider));
        const frame = { x: 0, y: 0, width: Number.max(width, plan?.crossLimits.width.minimum ?? 0), height: Number.max(height, plan?.crossLimits.height.minimum ?? 0) };
        const placement = this.zoomedPane === null ? (plan?.place(frame) ?? emptyPlacement) : { ...emptyPlacement, frames: [[this.zoomedPane, { x: 0, y: 0, width, height }] as const] };
        return new Arrangement({ frames: new Map(placement.frames), rows: [...placement.rows, ...Array.fromNullishOr(placement.openRow)], thickness: divider });
    }

    // --- [EDITS]

    #rebuild(onPane: (pane: string) => Node | null, onSplit = rebuildSplit(), zoomedPane = this.zoomedPane): SplitTree {
        const root = this.root === null ? null : fold<Node | null>(this.root, onPane, onSplit);
        return SplitTree.make({ root, zoomedPane: root !== null && zoomedPane !== null && listPanes(root).includes(zoomedPane) ? zoomedPane : null });
    }

    insert(pane: string, { referencePane, side, ratio = 0.5 }: { readonly referencePane: string; readonly side: typeof Side.Type; readonly ratio?: number }): SplitTree {
        const { axis, isBefore } = sides[side];
        const addedPane = createPane(pane);
        const split = (target: Node): Node => ({ _tag: 'Split', axis, ratio: clampRatio(isBefore ? ratio : 1 - ratio), first: isBefore ? addedPane : target, second: isBefore ? target : addedPane });
        const insertPane = () => this.#rebuild((current) => (current === referencePane ? split(createPane(current)) : createPane(current)), rebuildSplit(), null);
        const unchanged = this.root === null ? SplitTree.make({ root: addedPane, zoomedPane: null }) : this;
        return this.panes.includes(referencePane) && !this.panes.includes(pane) ? insertPane() : unchanged;
    }

    filter(predicate: (pane: string) => boolean): SplitTree {
        return this.panes.every(predicate) ? this : this.#rebuild((pane) => (predicate(pane) ? createPane(pane) : null));
    }

    resize(changes: readonly (typeof Change.Type)[]): SplitTree {
        const changesByDivider = new Map(changes.map(({ divider, ...change }) => [divider, { ...(change.collapsed === undefined && change), collapsed: change.collapsed }]));
        return this.#rebuild(
            createPane,
            rebuildSplit((split) => changesByDivider.get(getDivider(split)) ?? {}),
        );
    }

    swap(first: string, second: string): SplitTree {
        const exchangedPanes = new Map([
            [first, second],
            [second, first],
        ]);
        return this.#rebuild((pane) => createPane(exchangedPanes.get(pane) ?? pane));
    }

    equalize(divider?: string): SplitTree {
        const equalizeSplit = (split: Split, first: { readonly node: Node; readonly inline: number; readonly block: number }, second: typeof first) => {
            const { axis } = split;
            const crossAxis = axis === 'inline' ? 'block' : 'inline';
            const count = first[axis] + second[axis];
            const ratio = divider === undefined || divider === getDivider(split) ? first[axis] / count : split.ratio;
            const { extent, ...rest } = split;
            const node: Node = { ...rest, first: first.node, second: second.node, ratio, ...(ratio === split.ratio && extent !== undefined && { extent }) };
            return { inline: count, block: count, [crossAxis]: Number.max(first[crossAxis], second[crossAxis]), node };
        };
        const root = this.root === null ? null : fold(this.root, (pane) => ({ node: createPane(pane), inline: 1, block: 1 }), equalizeSplit).node;
        return Equal.equals(root, this.root) ? this : SplitTree.make({ root, zoomedPane: this.zoomedPane });
    }

    zoom(pane: string | null): SplitTree {
        return SplitTree.make({ root: this.root, zoomedPane: pane !== null && this.panes.includes(pane) ? pane : null });
    }

    reveal(pane: string): SplitTree {
        const expand = ({ collapsed, ...split }: Split) => {
            const branch = collapsed === undefined ? undefined : split[collapsed];
            return branch?._tag === 'Pane' && branch.pane === pane ? { collapsed: undefined } : {};
        };
        return this.visible.includes(pane) || !this.panes.includes(pane) ? this : this.#rebuild(createPane, rebuildSplit(expand), null);
    }

    collapse(pane: string): Option.Option<SplitTree> {
        const findBranch = (split: Split) => Array.findFirst(['first', 'second'] as const, (branch) => split[branch]._tag === 'Pane' && listPanes(split[branch]).includes(pane));
        const tree = this.#rebuild(
            createPane,
            rebuildSplit((split) => Record.getSomes({ collapsed: findBranch(split) })),
        );
        return Option.liftPredicate(tree, ({ visible }) => !visible.includes(pane));
    }

    adjacent(pane: string | null, offset: 1 | -1): string | undefined {
        const { visible } = this;
        const index = pane === null ? -1 : visible.indexOf(pane);
        return index === -1 ? visible.at(offset === 1 ? 0 : -1) : visible[(index + offset + visible.length) % visible.length];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SplitTree };
