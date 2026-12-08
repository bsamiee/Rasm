import { Array, Match, Option, Struct } from 'effect';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Checkbox, SortableList, type SortableListAnnouncement, type SortableListProps } from 'effect/ui/kit';
import { GripVertical } from 'lucide';
import { Icon } from '#/icon';
import { ActionMenu } from '#/interaction/action-menu';

// --- [TYPES] ---------------------------------------------------------------------------

interface Item {
    readonly id: string;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toggleSelection = (selected: readonly string[], id: string, checked: boolean): readonly string[] => (checked ? Array.dedupe([...selected, id]) : selected.filter((entry) => entry !== id));

const pruneSelection = (selected: readonly string[], items: readonly Item[]): readonly string[] => Array.intersection(selected, items.map(Struct.get('id')));

const moveByIndex = <T>(items: readonly T[], from: number, to: number): readonly T[] =>
    Option.liftPredicate(from, (index) => index !== to && index >= 0 && to >= 0 && index < items.length && to < items.length).pipe(
        Option.flatMap((index) => Array.get(items, index)),
        Option.match({
            onNone: () => items,
            onSome: (moved) => {
                const without = Array.remove(items, from);
                return [...without.slice(0, to), moved, ...without.slice(to)];
            },
        }),
    );

const moveSelection = <T extends Item>(items: readonly T[], movedIds: readonly string[], targetId: string): readonly T[] =>
    Option.all([Array.findFirstIndex(items, ({ id }) => id === targetId), Array.findFirstIndex(items, ({ id }) => movedIds.includes(id))]).pipe(
        Option.map(([target, first]) => Array.splitAt(items, target + Number(target >= first))),
        Option.match({
            onNone: () => items,
            onSome: ([before, after]) => [...before.filter(({ id }) => !movedIds.includes(id)), ...items.filter(({ id }) => movedIds.includes(id)), ...after.filter(({ id }) => !movedIds.includes(id))],
        }),
    );

const formatAnnouncement = <T extends Item>(items: readonly T[], labelOf: (item: T) => string, announcement: SortableListAnnouncement | undefined): string | undefined =>
    Option.fromUndefinedOr(announcement).pipe(
        Option.map((event) => {
            const label = Array.findFirst(items, ({ id }) => id === event.id).pipe(
                Option.map(labelOf),
                Option.getOrElse(() => event.id),
            );
            const position = `position ${event.position} of ${event.count}.`;
            return Match.valueTags(event, {
                PickedUp: () => `${label} picked up, ${position} Use arrow keys to move, press again to drop, or Escape to cancel.`,
                Moved: () => `${label} moved to ${position}`,
                Dropped: () => `${label} dropped at ${position}`,
                Cancelled: () => `${label} move cancelled, ${position}`,
            });
        }),
        Option.getOrUndefined,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const view = <T extends Item, Msg, R = never>(
    h: Html.H<Msg>,
    {
        items,
        selected,
        labelOf,
        moveLabel,
        selectLabel = (label) => `Select ${label}`,
        reorderLabel = (label) => `Reorder ${label}`,
        announce = (announcement) => formatAnnouncement(items, labelOf, announcement),
        disabled,
        orientation,
        onToggle,
        onReorder,
        onMove,
        renderBulkActions,
        renderItem,
    }: {
        readonly items: readonly T[];
        readonly selected: readonly string[];
        readonly labelOf: (item: T) => string;
        readonly moveLabel: string;
        readonly selectLabel?: ((label: string) => string) | undefined;
        readonly reorderLabel?: ((label: string) => string) | undefined;
        readonly announce?: ((announcement: SortableListAnnouncement | undefined) => string | undefined) | undefined;
        readonly disabled?: boolean | undefined;
        readonly orientation?: SortableListProps['orientation'];
        readonly onToggle: (id: string, checked: boolean) => Msg;
        readonly onReorder: (from: number, to: number) => Msg;
        readonly onMove: (movedIds: readonly string[], targetId: string) => Msg;
        readonly renderBulkActions?: ((selected: readonly string[]) => View.Content<Msg, R>) | undefined;
        readonly renderItem: (item: T) => View.Content<Msg, R>;
    },
) => {
    const active = new Set(pruneSelection(selected, items));
    return h.div.attr('data-reorderable', '').children(
        active.size > 0 && renderBulkActions !== undefined ? h.div.attr('data-reorderable-bulk', '').children(renderBulkActions([...active])) : undefined,
        SortableList(h, {
            props: { items: items.map(Struct.get('id')), disabled, orientation },
            onEmit: ({ from, to }) => onReorder(from, to),
            view: (sortable) =>
                h.div(
                    sortable.list(h.ul.attr('data-reorderable-list', '')).children(
                        items.map((item) => {
                            const label = labelOf(item);
                            const moved = active.has(item.id) ? active : new Set([item.id]);
                            return sortable.item({ element: h.li.attr('data-reorderable-item', '').key(item.id), id: item.id }).children(
                                Checkbox(h, {
                                    key: `select-${item.id}`,
                                    props: { checked: active.has(item.id), disabled },
                                    onEmit: { Toggled: ({ checked }) => onToggle(item.id, checked) },
                                    view: (checkbox) => checkbox.root(h.button.attrs({ 'data-reorderable-checkbox': '', 'aria-label': selectLabel(label) })).children(checkbox.indicator(h.span.attr('data-reorderable-checkbox-indicator', ''))),
                                }),
                                sortable
                                    .handle({ element: h.button.attr('data-reorderable-handle', ''), id: item.id })
                                    .attr('aria-label', reorderLabel(label))
                                    .children(Icon(h, GripVertical, { size: 16 })),
                                ActionMenu(h, {
                                    key: `move-${item.id}`,
                                    props: { label: moveLabel, ariaLabel: `${moveLabel} ${label}`, items: items.map((target) => ({ value: target.id, label: labelOf(target), disabled: moved.has(target.id) })), disabled },
                                    onEmit: { Picked: ({ value }) => onMove([...moved], value) },
                                }),
                                renderItem(item),
                            );
                        }),
                    ),
                    sortable.status(h.div.attr('data-reorderable-status', '')).children(announce(sortable.announcement)),
                ),
        }),
    );
};

const Reorderable = { toggleSelection, pruneSelection, moveByIndex, moveSelection, formatAnnouncement, view } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reorderable };
