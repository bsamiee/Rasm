import { type SunburstNode, type SunburstParentOptions, sunburst } from '@tanstack/charts/hierarchy/sunburst';
import { type PolarMark, type PolarOptions, polar } from '@tanstack/charts/polar';
import type { ChartMark } from '@tanstack/charts/types';
import { fitPolar } from '#/fit-polar';
import { Parts, type TreeNode, type TreeOptions } from '#/scene/parts';

// --- [VALUES] --------------------------------------------------------------------------

const UNSEEN = 1e-9;

// --- [TYPES] ---------------------------------------------------------------------------

type Ring<Row> = TreeNode<Row> & { readonly parentId: string | null; readonly size: number };

type RingNode<Row> = SunburstNode<Ring<Row>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const nestedSunburst = <Row extends object>(
    rows: readonly Row[],
    {
        levels,
        detail,
        place,
        fontSize,
        fontWeight,
        rings = {},
        circle = {},
        ...options
    }: TreeOptions<Row> & {
        readonly levels?: number;
        readonly detail?: (node: TreeNode<Row>) => string;
        readonly rings?: Omit<SunburstParentOptions<Ring<Row>>, 'delimiter' | 'nodeId' | 'parentId' | 'path' | 'rootId' | 'sort' | 'value' | 'visibleDepth'>;
        readonly circle?: Omit<PolarOptions<readonly PolarMark<RingNode<Row>, number, number, never, never>[]>, 'marks' | 'scales'>;
    } & Pick<Parameters<typeof fitPolar>[1], 'fontSize' | 'fontWeight' | 'place'>,
): ChartMark<RingNode<Row>, string, number, never, never> => {
    const { opened, total, nodeOf, isListed } = Parts.tree(rows, options);
    const parts = (opened?.descendants() ?? []).filter(isListed).map((node): Ring<Row> => ({ ...nodeOf(node), parentId: node === opened ? null : (node.parent?.id ?? null), size: Math.max(node.data?.size ?? 0, node.children === undefined ? total * UNSEEN : 0) }));
    const names = new Map(parts.map(({ id, name }) => [id, name]));
    const [first] = parts;
    const around = `${first?.id}:whole`;
    const nested =
        first === undefined || parts.length > 1
            ? parts
            : [
                  { ...first, id: around, size: 0 },
                  { ...first, parentId: around },
              ];
    const marks = nested.length === 0 ? [] : [sunburst(nested, { nodeId: 'id', parentId: 'parentId', value: 'size', color: ({ branchId }) => names.get(branchId ?? ''), ...rings, ...(levels !== undefined && { visibleDepth: levels }) })];
    return fitPolar(polar({ ...circle, marks, scales: { angle: null, radius: null } }), {
        name: ({ data, name }) => data?.name ?? name,
        value: ({ data }) => data?.value ?? 0,
        ...(detail !== undefined && { detail: ({ data }) => (data === null ? '' : detail(data)) }),
        ...(place !== undefined && { place }),
        ...(fontSize !== undefined && { fontSize }),
        ...(fontWeight !== undefined && { fontWeight }),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { nestedSunburst };
