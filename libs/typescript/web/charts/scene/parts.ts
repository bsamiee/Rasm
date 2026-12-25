import type { TransformValue } from '@tanstack/charts/transform';
import { type HierarchyNode, stratify } from 'd3-hierarchy';
import { Number, Predicate } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Identity<Row> = { readonly path: (row: Row) => string } | { readonly id: (row: Row) => string; readonly parentId: (row: Row) => string | null | undefined };

interface Part<Row> {
    readonly row: Row;
    readonly amount: number | undefined;
    readonly size: number | undefined;
}

type PartNode<Row> = HierarchyNode<Part<Row> | null>;

interface TreeNode<Row> {
    readonly id: string;
    readonly name: string;
    readonly value: number;
    readonly share: number;
    readonly ancestorIds: readonly string[];
    readonly opens: boolean;
    readonly row: Row | null;
}

type TreeOptions<Row> = Identity<Row> & { readonly value: TransformValue<Row, number | null | undefined>; readonly name?: ((node: Pick<TreeNode<Row>, 'id' | 'row'>) => string) | undefined; readonly root?: string | undefined; readonly sort?: ((one: PartNode<Row>, other: PartNode<Row>) => number) | undefined };

// --- [OPERATIONS] ----------------------------------------------------------------------

const amounts = <Row extends object>(rows: readonly Row[], value: TransformValue<Row, number | null | undefined>): readonly Part<Row>[] =>
    rows.map((row, index) => {
        const amount: unknown = Predicate.isFunction(value) ? value(row, { index, data: rows }) : row[value];
        return Predicate.isNumber(amount) && globalThis.Number.isFinite(amount) ? { row, amount, size: Math.max(0, amount) } : { row, amount: undefined, size: undefined };
    });

const stratified = <Row extends object>(parts: readonly Part<Row>[], identity: Identity<Row>): PartNode<Row> => {
    const read =
        <A>(from: (row: Row) => A) =>
        (part: Part<Row> | null) =>
            part === null ? undefined : from(part.row);
    const build = stratify<Part<Row> | null>();
    return ('path' in identity ? build.path((part) => read(identity.path)(part) ?? '') : build.id(read(identity.id)).parentId(read(identity.parentId)))([...parts]);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Parts = {
    amounts,
    tree: <Row extends object>(rows: readonly Row[], { value, name = ({ id }) => id.slice(id.lastIndexOf('/') + 1), root, sort, ...identity }: TreeOptions<Row>) => {
        const summed = rows.length === 0 ? null : stratified(amounts(rows, value), identity).sum((part) => part?.size ?? 0);
        const whole = summed === null || sort === undefined ? summed : summed.sort(sort);
        const titleOf = ({ id = '', data }: PartNode<Row>) => name({ id, row: data?.row ?? null });
        const branches = whole === null ? [] : (whole.children ?? [whole]);
        const branchNames = new Map(branches.flatMap((branch) => branch.descendants().map(({ id = '' }) => [id, titleOf(branch)] as const)));
        const opened = whole?.find(({ id }) => id === root) ?? whole;
        const total = opened?.value ?? 0;
        const nodeOf = (node: PartNode<Row>): TreeNode<Row> => ({
            id: node.id ?? '',
            name: titleOf(node),
            value: Number.sumAll(node.descendants().map(({ data }) => data?.amount ?? 0)),
            share: (node.value ?? 0) / total,
            ancestorIds: node
                .ancestors()
                .slice(1)
                .flatMap(({ id }) => id ?? []),
            opens: node.children !== undefined,
            row: node.data?.row ?? null,
        });
        return { opened: total > 0 ? opened : null, total, branches: branches.map(titleOf), branchNames, titleOf, nodeOf, isListed: ({ children, data }: PartNode<Row>) => children !== undefined || data?.amount !== undefined };
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Parts, type TreeNode, type TreeOptions };
