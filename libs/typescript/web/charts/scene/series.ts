import type { ChartPoint, ResolvedColorScale, SceneGroup, SceneNode, SceneStyle } from '@tanstack/charts/types';
import { UndefinedOr } from 'effect';
import { ownersOf } from '#/scene/owners';

// --- [TYPES] ---------------------------------------------------------------------------

class SceneSeries {
    readonly #slots: ReadonlyMap<string, number>;

    readonly #painted: ReadonlyMap<string, string>;

    constructor({ domain, map, kind = 'categorical' }: ResolvedColorScale) {
        const names = kind === 'categorical' ? domain : [];
        this.#slots = new Map(names.map((name, slot) => [`${name}`, slot]));
        this.#painted = new Map(names.map((name) => [map(name), `${name}`]));
    }

    slot(name: string): number | undefined {
        return this.#slots.get(name);
    }

    nameOf({ group, groupLabel, color }: ChartPoint): string {
        return this.#slots.has(groupLabel) || group !== null ? groupLabel : (this.#painted.get(color) ?? groupLabel);
    }

    ofNode(node: SceneNode): string | undefined {
        const [owner] = ownersOf(node);
        return owner === undefined ? undefined : this.nameOf(owner);
    }

    restyle(nodes: readonly SceneNode[], change: (leaf: Exclude<SceneNode, SceneGroup>, name: string) => SceneStyle): readonly SceneNode[] {
        return nodes.map((node) => (node.kind === 'group' ? { ...node, children: this.restyle(node.children, change) } : UndefinedOr.match(this.ofNode(node), { onUndefined: () => node, onDefined: (name) => ({ ...node, style: { ...node.style, ...change(node, name) } }) })));
    }

    dim(nodes: readonly SceneNode[], emphasis: string | null, opacity: number): readonly SceneNode[] {
        return emphasis === null ? nodes : this.restyle(nodes, (_leaf, name) => (name === emphasis ? {} : { opacity }));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SceneSeries };
