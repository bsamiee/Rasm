import type { ChartKey, ChartPoint, ResolvedColorScale, SceneGroup, SceneNode, SceneStyle } from '@tanstack/charts/types';
import { quantile } from 'd3-array';
import { Array, Number, Order, Predicate, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const LOWER: Readonly<Record<Exclude<ResolvedColorScale['kind'], 'categorical' | undefined>, (domain: readonly number[], index: number, count: number) => number | undefined>> = {
    continuous: (domain, index, count) => domain[Math.round((index * (domain.length - 1)) / Math.max(1, count - 1))],
    quantize: ([start = 0, end = 0], index, count) => start + (index * (end - start)) / count,
    threshold: (domain, index) => domain[index - 1],
    quantile: (values, index, count) => quantile(values, index / count),
};

// --- [TYPES] ---------------------------------------------------------------------------

type Leaf = Exclude<SceneNode, SceneGroup>;

class SceneSeries {
    readonly #slots: ReadonlyMap<string, number>;

    readonly #painted: ReadonlyMap<string, string>;

    readonly legend: readonly { readonly key: string; readonly value: ChartKey | undefined; readonly color: string }[];

    constructor({ domain, range, thresholds, map, kind = 'categorical' }: ResolvedColorScale) {
        const names = kind === 'categorical' ? domain : [];
        const categories = names.map((value) => ({ key: `${value}`, value, color: map(value) }));
        this.#slots = new Map(categories.map(({ key }, slot) => [key, slot]));
        this.#painted = new Map(categories.map(({ key, color }) => [color, key]));
        const numbers = domain.filter(Predicate.isNumber);
        this.legend = kind === 'categorical' ? categories : range.map((color, index) => ({ key: `${index}`, value: thresholds === undefined ? LOWER[kind](numbers, index, range.length) : thresholds[index - 1], color }));
    }

    static unitsOf(nodes: readonly SceneNode[]): readonly SceneNode[] {
        return nodes.flatMap((node) => (node.kind !== 'group' || isPlaced(node) ? [node] : SceneSeries.unitsOf(node.focus === undefined ? node.children : [])));
    }

    samples(nodes: readonly SceneNode[]): ReadonlyMap<string, readonly SceneNode[]> {
        const shapes = SceneSeries.unitsOf(nodes).filter(({ kind }) => kind !== 'label');
        const shapesByName = Array.groupBy(shapes, (unit) => this.ofNode(unit) ?? '');
        return new Map(Object.entries(shapesByName).map(([name, units]) => [name, Object.values(Array.groupBy(units, ({ kind }) => kind)).map((alike) => Array.max(alike, byOpacity))]));
    }

    static leavesOf(nodes: readonly SceneNode[]): readonly Leaf[] {
        return nodes.flatMap((node) => (node.kind === 'group' ? SceneSeries.leavesOf(node.focus === undefined || isPlaced(node) ? node.children : []) : [node]));
    }

    static ownersOf(node: SceneNode): readonly ChartPoint[] {
        const interaction = 'interaction' in node ? node.interaction : undefined;
        return interaction?.points ?? node.pointOwners ?? Array.fromNullishOr(interaction?.point ?? node.pointOwner);
    }

    static adopt(nodes: readonly SceneNode[], points: readonly ChartPoint[]): readonly SceneNode[] {
        return nodes.map((node) => {
            const isOrphan = (node.kind === 'area' || node.kind === 'polyline') && SceneSeries.ownersOf(node).length === 0;
            const adopted = isOrphan ? { ...node, pointOwners: points.filter(({ key }) => key.startsWith(`${node.key}:`)) } : node;
            return node.kind === 'group' ? { ...node, children: SceneSeries.adopt(node.children, points) } : adopted;
        });
    }

    static keep(nodes: readonly SceneNode[], holds: (unit: SceneNode) => boolean): readonly SceneNode[] {
        return nodes.flatMap((node) => (node.kind !== 'group' || isPlaced(node) ? [node].filter(holds) : [{ ...node, children: SceneSeries.keep(node.children, holds) }]));
    }

    slot(name: string): number | undefined {
        return this.#slots.get(name);
    }

    nameOf({ group, groupLabel, color }: ChartPoint): string {
        return this.#slots.has(groupLabel) || group !== null ? groupLabel : (this.#painted.get(color) ?? groupLabel);
    }

    ofNode(node: SceneNode): string | undefined {
        const leaf = node.kind === 'group' ? SceneSeries.leavesOf([node])[0] : node;
        return UndefinedOr.map(leaf === undefined ? undefined : SceneSeries.ownersOf(leaf)[0], (owner) => this.nameOf(owner));
    }

    restyle(nodes: readonly SceneNode[], change: (leaf: Leaf, name: string) => SceneStyle): readonly SceneNode[] {
        return nodes.map((node) => (node.kind === 'group' ? { ...node, children: this.restyle(node.children, change) } : UndefinedOr.match(this.ofNode(node), { onUndefined: () => node, onDefined: (name) => ({ ...node, style: { ...node.style, ...change(node, name) } }) })));
    }

    static raise(nodes: readonly SceneNode[], leads: (unit: SceneNode) => boolean): readonly SceneNode[] {
        const alike = Array.match(nodes, { onEmpty: () => [], onNonEmpty: Array.groupWith((one, other) => one.kind === other.kind && one.className === other.className) });
        return alike.flatMap((run) => {
            const raised = run.map((node) => (node.kind === 'group' && !isPlaced(node) ? { ...node, children: SceneSeries.raise(node.children, leads) } : node));
            const { front = [], back = [] } = Object.groupBy(raised, (node) => (SceneSeries.unitsOf([node]).some(leads) ? 'front' : 'back'));
            return [...back, ...front];
        });
    }

    dim(nodes: readonly SceneNode[], emphasis: string | null, opacity: number): readonly SceneNode[] {
        return emphasis === null ? nodes : this.restyle(nodes, (_leaf, name) => (name === emphasis ? {} : { opacity }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const byOpacity = Order.mapInput(Number.Order, (unit: SceneNode) => ('style' in unit ? (unit.style.fillOpacity ?? 1) : 1));

const isPlaced = ({ translateX, translateY, children }: SceneGroup): boolean => (translateX !== undefined || translateY !== undefined) && children.length === 1 && children.every(({ kind }) => kind !== 'group');

// --- [EXPORTS] -------------------------------------------------------------------------

export { SceneSeries };
