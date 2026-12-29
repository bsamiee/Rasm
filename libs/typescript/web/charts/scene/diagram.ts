import { createMarkWithScaleValues } from '@tanstack/charts/mark/scale-values';
import type { ChartMarkStateContext, ChartPoint, MarkResolvedLayoutContext, MarkScene } from '@tanstack/charts/types';
import { Record } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const diagram = <Data>({
    name,
    className,
    groups,
    dimmedOpacity,
    related,
    layout,
}: {
    readonly name: string;
    readonly className: string;
    readonly groups: readonly string[];
    readonly dimmedOpacity: number;
    readonly related: (focus: Data, datum: Data) => boolean;
    readonly layout: (
        context: MarkResolvedLayoutContext,
        mirrored: boolean,
    ) => (point: (anchor: Pick<ChartPoint<Data, string, number>, 'datum' | 'datumIndex' | 'key' | 'xValue' | 'yValue' | 'x' | 'y'> & { readonly group: string; readonly steps: Record.ReadonlyRecord<string, string | undefined> }) => ChartPoint<Data, string, number>) => MarkScene<Data, string, number>;
}) =>
    createMarkWithScaleValues<Data, string, number, never, never>(({ markIndex }) => {
        const id = `${name}-${markIndex}`;
        const keyOf = (key: string) => `${id}:${key}`;
        return {
            id,
            channels: {},
            seriesFromColor: true,
            resolveLayout: (context) => {
                const draw = layout(context, context.layout.typography?.direction === 'rtl');
                return {
                    channels: { color: { scale: 'color', values: groups } },
                    states: { data: [], definitions: [{ when: ({ datum, focus }: ChartMarkStateContext<Data>) => !related(focus.primary.datum, datum), style: { opacity: dimmedOpacity } }] },
                    render: ({ color }) => {
                        const { nodes, ...scene } = draw(({ key, group, steps, ...anchor }) => ({ ...anchor, key: keyOf(key), markId: id, group, groupLabel: group, color: color(group), steps: Record.map(steps, (next = key) => keyOf(next)) }));
                        return { ...scene, nodes: [{ kind: 'group', key: id, className, ariaHidden: true, children: nodes }] };
                    },
                };
            },
        };
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { diagram };
