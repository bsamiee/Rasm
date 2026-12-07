import { Array, Match, Option } from 'effect';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Checkbox, SortableList, type SortableListAnnouncement } from 'effect/ui/kit';
import { GripVertical } from 'lucide';
import { Icon } from '#/icon';
import { ActionMenu } from '#/interaction/action-menu';

// --- [TYPES] ---------------------------------------------------------------------------

interface ViewOptions<T, Msg, R = never> {
    readonly items: readonly T[];
    readonly selected: readonly string[];
    readonly keyOf: (item: T) => string;
    readonly labelOf: (item: T) => string;
    readonly moveLabel: string;
    readonly selectLabel?: ((label: string) => string) | undefined;
    readonly reorderLabel?: ((label: string) => string) | undefined;
    readonly formatAnnouncement?: ((announcement: SortableListAnnouncement | undefined) => string) | undefined;
    readonly disabled?: boolean | undefined;
    readonly orientation?: 'horizontal' | 'vertical' | undefined;
    readonly onToggle: (id: string, checked: boolean) => Msg;
    readonly onReorder: (from: number, to: number) => Msg;
    readonly onMove: (movedIds: readonly string[], targetId: string) => Msg;
    readonly renderBulkActions?: ((selected: readonly string[]) => View.Content<Msg, R>) | undefined;
    readonly renderItem: (item: T) => View.Content<Msg, R>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toggleSelection = (selected: readonly string[], id: string, checked: boolean): readonly string[] => (checked ? Array.dedupe([...selected, id]) : selected.filter((entry) => entry !== id));

const pruneSelection = <T>(selected: readonly string[], items: readonly T[], keyOf: (item: T) => string): readonly string[] => {
    const valid = new Set(items.map(keyOf));
    return selected.filter((id) => valid.has(id));
};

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

const moveSelection = <T>(items: readonly T[], movedIds: ReadonlySet<string>, targetId: string, keyOf: (item: T) => string): readonly T[] =>
    Option.all([Array.findFirstIndex(items, (item) => keyOf(item) === targetId), Array.findFirstIndex(items, (item) => movedIds.has(keyOf(item)))]).pipe(
        Option.match({
            onNone: () => items,
            onSome: ([targetIndex, firstMovedIndex]) => {
                const [before, after] = Array.splitAt(items, targetIndex + (targetIndex < firstMovedIndex ? 0 : 1));
                return [...before.filter((item) => !movedIds.has(keyOf(item))), ...items.filter((item) => movedIds.has(keyOf(item))), ...after.filter((item) => !movedIds.has(keyOf(item)))];
            },
        }),
    );

const formatAnnouncement = <T>(items: readonly T[], keyOf: (item: T) => string, labelOf: (item: T) => string, announcement: SortableListAnnouncement | undefined): string =>
    Option.match(Option.fromUndefinedOr(announcement), {
        onNone: () => '',
        onSome: (event) => {
            const label = Array.findFirst(items, (item) => keyOf(item) === event.id).pipe(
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
        },
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const view = <T, Msg, R = never>(h: Html.H<Msg>, options: ViewOptions<T, Msg, R>) => {
    const {
        items,
        selected,
        keyOf,
        labelOf,
        moveLabel,
        selectLabel = (label) => `Select ${label}`,
        reorderLabel = (label) => `Reorder ${label}`,
        formatAnnouncement: announce = (event) => formatAnnouncement(items, keyOf, labelOf, event),
        disabled,
        orientation,
        onToggle,
        onReorder,
        onMove,
        renderBulkActions,
        renderItem,
    } = options;
    const selectedSet = new Set(pruneSelection(selected, items, keyOf));
    const activeSelected = [...selectedSet];
    return h.div.attr('data-reorderable', '').children(
        activeSelected.length > 0 && renderBulkActions !== undefined ? h.div.attr('data-reorderable-bulk', '').children(renderBulkActions(activeSelected)) : undefined,
        SortableList(h, {
            props: { items: items.map(keyOf), disabled, orientation },
            onEmit: ({ from, to }) => onReorder(from, to),
            view: (sortable) =>
                h.div(
                    sortable.list(h.ul.attr('data-reorderable-list', '')).children(
                        items.map((item) => {
                            const id = keyOf(item);
                            const label = labelOf(item);
                            const isSelected = selectedSet.has(id);
                            const moved = isSelected ? selectedSet : new Set([id]);
                            return sortable.item({ element: h.li.attr('data-reorderable-item', '').key(id), id }).children(
                                Checkbox(h, {
                                    key: `select-${id}`,
                                    props: { checked: isSelected, disabled },
                                    onEmit: { Toggled: ({ checked }) => onToggle(id, checked) },
                                    view: (cb) => cb.root(h.button.attrs({ 'data-reorderable-checkbox': '', 'aria-label': selectLabel(label) })).children(cb.indicator(h.span.attr('data-reorderable-checkbox-indicator', ''))),
                                }),
                                sortable
                                    .handle({ element: h.button.attr('data-reorderable-handle', ''), id })
                                    .attr('aria-label', reorderLabel(label))
                                    .children(Icon.lucide(h, GripVertical, { size: 16 })),
                                ActionMenu(h, {
                                    key: `move-${id}`,
                                    props: { label: moveLabel, ariaLabel: `${moveLabel} ${label}`, items: items.map((target) => ({ value: keyOf(target), label: labelOf(target), disabled: moved.has(keyOf(target)) })), disabled },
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
