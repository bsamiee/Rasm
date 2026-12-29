import { Record, Struct } from 'effect';
import type { View } from 'effect/ui';
import type { Localized } from '#/localized';
import { PanesFrame } from '#/panes/frame';
import { SplitTree } from '#/panes/split-tree';
import { Part } from '#/part';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Frame = Part(PanesFrame);

const SplitView = <Msg, R = never>(
    h: Localized<Msg>,
    {
        key,
        label,
        axis = 'inline',
        panes,
        current = null,
        onSizes,
    }: {
        readonly key?: string;
        readonly label: string;
        readonly axis?: typeof SplitTree.Axis.Type;
        readonly panes: readonly (typeof SplitTree.Limit.Type & { readonly id: string; readonly title: string; readonly size?: number; readonly content: () => View.Input<Msg, R> })[];
        readonly current?: string | null;
        readonly onSizes?: (sizes: Readonly<Record<string, number>>) => Msg;
    },
) => {
    const tree = SplitTree.fromSizes(
        panes.map(({ id, size = 1 }) => [id, size]),
        axis,
    );
    const formatTitles = (ids: readonly string[]) =>
        panes
            .filter(({ id }) => ids.includes(id))
            .map(({ title }) => title)
            .join(', ');
    return Frame<Msg, R>(h, {
        ...(key !== undefined && { key }),
        props: { tree, active: current, limits: Record.fromIterableWith(panes, (pane) => [pane.id, Struct.pick(pane, Struct.keys(SplitTree.Limit.fields))]), isUncontrolled: onSizes === undefined },
        onEmit: { Resized: ({ changes }) => onSizes?.(tree.resize(changes).sizes), Equalized: ({ divider }) => onSizes?.(tree.equalize(divider).sizes), Activated: () => undefined },
        view: (frame) =>
            frame.root(h.div.attrs({ role: 'group', 'aria-label': label })).children(
                panes.map(({ id, title, content }) => frame.pane(h.section.key(id).attr('aria-label', title), id).attr('tabindex', '0').children(content())),
                frame.dividers.map((divider) => frame.divider(h.div.key(`divider ${divider.divider}`), divider, formatTitles)),
            ),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SplitView };
