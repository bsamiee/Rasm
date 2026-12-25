import { type PolarLayoutContext, type PolarLength, type PolarOptions, polar, radialArc, type RadialArcOptions } from '@tanstack/charts/polar';
import type { ChartMark } from '@tanstack/charts/types';
import { type HierarchyRectangularNode, partition } from 'd3-hierarchy';
import { arc } from 'd3-shape';
import { Number, Predicate, Struct } from 'effect';
import { fitPolar } from '#/fit-polar';
import type { Hierarchy } from '#/hierarchy';

// --- [TYPES] ---------------------------------------------------------------------------

type Slice<Row extends object> = HierarchyRectangularNode<Hierarchy<Row>['root']['data']>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const nestedSunburst = <Row extends object>(
    whole: Hierarchy<Row>,
    {
        levels = Infinity,
        sort = () => 0,
        detail = () => '',
        gap = 2,
        innerRadius = 0,
        outerRadius = ({ radius }) => radius,
        cornerRadius = 0,
        ...options
    }: Omit<RadialArcOptions<Slice<Row>>, 'endAngle' | 'generator' | 'key' | 'padAngle' | 'padRadius' | 'startAngle'> &
        Pick<PolarOptions, 'endAngle' | 'guides' | 'inset' | 'radiusRatio' | 'startAngle'> &
        Pick<Parameters<typeof fitPolar>[1], 'fontSize' | 'fontWeight' | 'place'> & { readonly levels?: number; readonly sort?: Parameters<Hierarchy<Row>['root']['sort']>[0]; readonly detail?: (part: Slice<Row>['data'], share: number) => string; readonly gap?: number },
): ChartMark<Slice<Row>, string, number, never, never> => {
    const root = partition<Slice<Row>['data']>()(whole.root.copy().sort(sort));
    const rings = Number.clamp(root.height, { minimum: 1, maximum: levels });
    const slices = root.descendants().filter(({ depth, children }) => root.value !== 0 && (depth > 0 || children === undefined) && depth <= levels);
    const generator = (layout: PolarLayoutContext) => {
        const lengthOf = (length: PolarLength) => (Predicate.isFunction(length) ? length(layout) : length);
        const inner = lengthOf(innerRadius);
        const thickness = Math.max(0, lengthOf(outerRadius) - inner - gap * (rings - 1)) / rings;
        const outerOf = ({ depth }: Slice<Row>) => inner + Math.max(1, depth) * (thickness + gap) - gap;
        const angleOf = (share: number) => layout.startAngle + share * (layout.endAngle - layout.startAngle);
        return arc<Slice<Row>>()
            .innerRadius((slice) => outerOf(slice) - thickness)
            .outerRadius(outerOf)
            .startAngle(({ x0 }) => angleOf(Math.min(x0, 1 - 1e-6)))
            .endAngle(({ x1 }) => angleOf(x1))
            .cornerRadius(lengthOf(cornerRadius))
            .padRadius(outerOf)
            .padAngle((slice) => Math.min(gap / outerOf(slice), Math.abs(angleOf(slice.x1) - angleOf(slice.x0)) / 2));
    };
    const arcs = radialArc(slices, { color: ({ data }) => data.branch, ...Struct.omit(options, ['startAngle', 'endAngle']), key: ({ data }) => data.id, generator });
    return fitPolar(polar({ ...Struct.pick(options, ['startAngle', 'endAngle', 'inset', 'radiusRatio', 'guides']), marks: [{ ...arcs, initialize: (context) => ({ ...arcs.initialize(context), ...(options.color === undefined && { colorValues: whole.branches }) }) }], scales: { angle: null, radius: null } }), {
        ...Struct.pick(options, ['place', 'fontSize', 'fontWeight']),
        name: ({ data }) => data.name,
        value: ({ data }) => data.amount,
        detail: ({ data, x0, x1 }) => detail(data, x1 - x0),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { nestedSunburst };
