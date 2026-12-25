import type { TransformValue } from '@tanstack/charts/transform';
import { hierarchy, type HierarchyNode, stratify } from 'd3-hierarchy';
import { Array, Data, Option, Predicate, String, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type RowNode<Row> = HierarchyNode<{ readonly row: Row; readonly amount: number | undefined } | null>;

class Hierarchy<Row extends object> extends Data.Class<{ readonly root: HierarchyNode<{ readonly id: string; readonly name: string; readonly row: Row | null; readonly amount: number; readonly size: number; readonly branch: string }>; readonly branches: readonly string[] }> {
    static of<Row extends object>(
        source: Iterable<Row>,
        {
            value,
            name,
            ...identity
        }: ({ readonly path: (row: Row) => string } | { readonly id: (row: Row) => string; readonly parentId?: (row: Row) => string | null | undefined }) & { readonly value: TransformValue<Row, number | null | undefined>; readonly name?: (part: { readonly id: string; readonly row: Row | null }) => string },
    ): Hierarchy<Row> {
        const rows = Array.fromIterable(source);
        const amounts = rows.map((row, index) => {
            const amount: unknown = Predicate.isFunction(value) ? value(row, { index, data: rows }) : row[value];
            return { row, amount: Predicate.isNumber(amount) && Number.isFinite(amount) ? amount : undefined };
        });
        const top = Array.match(amounts, {
            onEmpty: (): RowNode<Row> => hierarchy<RowNode<Row>['data']>(null, () => null),
            onNonEmpty: (parts) =>
                'path' in identity
                    ? stratify<RowNode<Row>['data']>().path((part) => (part === null ? '' : identity.path(part.row)))([...parts])
                    : stratify<RowNode<Row>['data']>()
                          .id((part) => (part === null ? '*' : `/${identity.id(part.row)}`))
                          .parentId((part) => (part === null ? null : Option.match(Option.filter(Option.fromNullishOr(identity.parentId?.(part.row)), String.isNonEmpty), { onNone: () => '*', onSome: (parent) => `/${parent}` })))([null, ...parts]),
        });
        const [only = top, ...others] = top.data === null ? (top.children ?? []) : [];
        const whole = others.length === 0 ? only : top;
        const nodes = whole.sum((part) => part?.amount ?? 0).descendants();
        const named = ({ id: key = '', data }: RowNode<Row>) => {
            const id = 'path' in identity ? key : (UndefinedOr.map(data?.row, identity.id) ?? '');
            const last = 'path' in identity ? id.split('/').findLast(String.isNonEmpty) : undefined;
            return { id, name: name?.({ id, row: data?.row ?? null }) ?? last ?? id };
        };
        const root = stratify<Hierarchy<Row>['root']['data']>()
            .id((_part, index) => nodes[index]?.id)
            .parentId((_part, index) => (index === 0 ? null : nodes[index]?.parent?.id))(
                nodes.map((node) => ({
                    ...named(node),
                    row: node.data?.row ?? null,
                    amount: node.children === undefined && node.data?.amount === undefined ? Number.NaN : (node.value ?? 0),
                    size: Math.max(0, node.data?.amount ?? 0),
                    branch: named(node.ancestors().find(({ parent }) => parent === whole) ?? whole).name,
                })),
            )
            .sum(({ size }) => size);
        return new Hierarchy({ root, branches: (root.children ?? [root]).map(({ data }) => data.name) });
    }

    open(id: string | undefined): Hierarchy<Row> {
        return new Hierarchy({ root: this.root.find(({ data }) => data.id === id) ?? this.root, branches: this.branches });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hierarchy };
