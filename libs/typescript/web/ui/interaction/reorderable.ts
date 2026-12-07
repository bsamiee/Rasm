import { Array, Match, Option } from 'effect';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Checkbox, SortableList, type SortableListAnnouncement } from 'effect/ui/kit';
import { GripVertical } from 'lucide';
import { Lucide } from '#/icons/lucide';
import { ActionMenu } from '#/interaction/action-menu';

// --- [TYPES] ---------------------------------------------------------------------------

interface ReorderableItem {
    readonly id: string;
    readonly label: string;
}

interface ReorderableClasses {
    readonly root?: string | undefined;
    readonly bulkActions?: string | undefined;
    readonly list?: string | undefined;
    readonly item?: string | undefined;
    readonly checkbox?: string | undefined;
    readonly checkboxIndicator?: string | undefined;
    readonly handle?: string | undefined;
    readonly moveTrigger?: string | undefined;
    readonly movePopup?: string | undefined;
    readonly moveItem?: string | undefined;
    readonly status?: string | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toggleSelection = (selected: readonly string[], id: string, checked: boolean): readonly string[] => (checked ? Array.dedupe([...selected, id]) : selected.filter((entry) => entry !== id));

const pruneSelection = <T extends ReorderableItem>(selected: readonly string[], items: readonly T[]): readonly string[] => {
    const valid = new Set(items.map(({ id }) => id));
    return selected.filter((id) => valid.has(id));
};

const moveByIndex = <T>(items: readonly T[], from: number, to: number): readonly T[] => {
    if (from === to || from < 0 || to < 0 || from >= items.length || to >= items.length) {
        return items;
    }
    return Option.match(Array.get(items, from), {
        onNone: () => items,
        onSome: (moved) => {
            const without = Array.remove(items, from);
            return [...without.slice(0, to), moved, ...without.slice(to)];
        },
    });
};

const moveSelection = <T extends ReorderableItem>(items: readonly T[], movedIds: ReadonlySet<string>, targetId: string): readonly T[] => {
    const targetIndex = items.findIndex(({ id }) => id === targetId);
    const firstMovedIndex = items.findIndex(({ id }) => movedIds.has(id));
    if (targetIndex === -1 || firstMovedIndex === -1) {
        return items;
    }
    const splitIndex = targetIndex + (targetIndex < firstMovedIndex ? 0 : 1);
    const [before, after] = Array.splitAt(items, splitIndex);
    return [...before.filter(({ id }) => !movedIds.has(id)), ...items.filter(({ id }) => movedIds.has(id)), ...after.filter(({ id }) => !movedIds.has(id))];
};

const formatAnnouncement = (items: readonly ReorderableItem[], announcement: SortableListAnnouncement | undefined): string => {
    if (announcement === undefined) {
        return '';
    }
    const label = items.find(({ id }) => id === announcement.id)?.label ?? announcement.id;
    return Match.value(announcement._tag).pipe(
        Match.when('PickedUp', () => `${label} picked up, position ${announcement.position} of ${announcement.count}. Use arrow keys to move, press again to drop, or Escape to cancel.`),
        Match.when('Moved', () => `${label} moved to position ${announcement.position} of ${announcement.count}.`),
        Match.when('Dropped', () => `${label} dropped at position ${announcement.position} of ${announcement.count}.`),
        Match.when('Cancelled', () => `${label} move cancelled, position ${announcement.position} of ${announcement.count}.`),
        Match.exhaustive,
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const view = <T extends ReorderableItem, Msg, R = never>(
    h: Html.H<Msg>,
    options: {
        readonly items: readonly T[];
        readonly selected: readonly string[];
        readonly moveLabel: string;
        readonly disabled?: boolean | undefined;
        readonly orientation?: 'horizontal' | 'vertical' | undefined;
        readonly classes?: ReorderableClasses | undefined;
        readonly onToggle: (id: string, checked: boolean) => Msg;
        readonly onReorder: (from: number, to: number) => Msg;
        readonly onMove: (movedIds: readonly string[], targetId: string) => Msg;
        readonly renderBulkActions?: ((selected: readonly string[]) => View.Content<Msg, R>) | undefined;
        readonly renderItem: (item: T) => View.Content<Msg, R>;
    },
) => {
    const { items, selected, moveLabel, disabled, orientation, classes, onToggle, onReorder, onMove, renderBulkActions, renderItem } = options;
    const selectedSet = new Set(pruneSelection(selected, items));
    const activeSelected = [...selectedSet];
    return h.div.class(classes?.root).children(
        activeSelected.length > 0 && renderBulkActions !== undefined ? h.div.class(classes?.bulkActions).children(renderBulkActions(activeSelected)) : undefined,
        SortableList(h, {
            props: { items: items.map(({ id }) => id), disabled, orientation },
            onEmit: ({ from, to }) => onReorder(from, to),
            view: (sortable) =>
                h.div(
                    sortable.list(h.ul.class(classes?.list)).children(
                        items.map((item) => {
                            const isSelected = selectedSet.has(item.id);
                            const moved = isSelected ? selectedSet : new Set([item.id]);
                            const moveTargets = items.map((target) => ({ value: target.id, label: target.label, disabled: moved.has(target.id) }));
                            return sortable.item({ element: h.li.class(classes?.item).key(item.id), id: item.id }).children(
                                Checkbox(h, {
                                    key: `select-${item.id}`,
                                    props: { checked: isSelected, disabled },
                                    onEmit: { Toggled: ({ checked }) => onToggle(item.id, checked) },
                                    view: (checkbox) => checkbox.root(h.button.class(classes?.checkbox).attr('aria-label', `Select ${item.label}`)).children(checkbox.indicator(h.span.class(classes?.checkboxIndicator))),
                                }),
                                sortable
                                    .handle({ element: h.button.class(classes?.handle), id: item.id })
                                    .attr('aria-label', `Reorder ${item.label}`)
                                    .children(Lucide(h, GripVertical, { size: 16 })),
                                ActionMenu(h, {
                                    key: `move-${item.id}`,
                                    props: {
                                        label: moveLabel,
                                        ariaLabel: `${moveLabel} ${item.label}`,
                                        items: moveTargets,
                                        disabled,
                                        triggerClass: classes?.moveTrigger,
                                        popupClass: classes?.movePopup,
                                        itemClass: classes?.moveItem,
                                    },
                                    onEmit: { Picked: ({ value }) => onMove([...moved], value) },
                                }),
                                renderItem(item),
                            );
                        }),
                    ),
                    sortable.status(h.div.class(classes?.status)).children(formatAnnouncement(items, sortable.announcement)),
                ),
        }),
    );
};

const Reorderable = { toggleSelection, pruneSelection, moveByIndex, moveSelection, view } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reorderable, type ReorderableClasses, type ReorderableItem };
