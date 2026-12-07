import { Lucide } from '@rasm/web-ui/icons/lucide';
import { ActionMenu } from '@rasm/web-ui/interaction/action-menu';
import { ConfirmDialog } from '@rasm/web-ui/interaction/confirm-dialog';
import { Reorderable } from '@rasm/web-ui/interaction/reorderable';
import { String } from 'effect';
import type { Renderer } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Button, Checkbox, Field, Input, SortableList } from 'effect/ui/kit';
import { Check, GripVertical } from 'lucide';
import { Choice } from '#/editor/choice';
import { Labels } from '#/media/labels';
import { Entry } from '#/model/portfolio';

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatAnnouncement = (entries: readonly Entry[], announcement: { readonly _tag: 'PickedUp' | 'Moved' | 'Dropped' | 'Cancelled'; readonly id: string; readonly position: number; readonly count: number } | undefined): string => {
    if (announcement === undefined) {
        return '';
    }
    const found = entries.find(({ id }) => id === announcement.id);
    const label = found === undefined ? announcement.id : Labels.entryTitle(found);
    if (announcement._tag === 'PickedUp') {
        return `${label} picked up, position ${announcement.position} of ${announcement.count}. Use arrow keys to move, press again to drop, or Escape to cancel.`;
    }
    if (announcement._tag === 'Moved') {
        return `${label} moved to position ${announcement.position} of ${announcement.count}.`;
    }
    if (announcement._tag === 'Dropped') {
        return `${label} dropped at position ${announcement.position} of ${announcement.count}.`;
    }
    return `${label} move cancelled, position ${announcement.position} of ${announcement.count}.`;
};

const List = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly entries: readonly Entry[];
        readonly selectedIds: readonly string[];
        readonly last: Entry['id'] | null;
        readonly isLocked: (keys: ReadonlySet<string>) => boolean;
        readonly onSelect: (id: Entry['id']) => Msg;
        readonly onToggle: (id: string, checked: boolean) => Msg;
        readonly onReorder: (from: number, to: number) => Msg;
        readonly onMove: (movedIds: readonly string[], targetId: string) => Msg;
        readonly onRemove: (keys: readonly string[]) => Msg;
    },
) => {
    const { entries, selectedIds, last, isLocked, onSelect, onToggle, onReorder, onMove, onRemove } = options;
    const pruned = Reorderable.pruneSelection(
        selectedIds,
        entries.map((entry) => ({ id: entry.id, label: Labels.entryTitle(entry) })),
    );
    const selectedSet = new Set(pruned);
    return h.div.class('reorderable-region').children(
        pruned.length > 0
            ? h.div.class('actions').children(
                  ConfirmDialog(h, {
                      key: 'bulk-remove-entries',
                      props: {
                          ...Labels.confirmation,
                          triggerLabel: `Remove ${Labels.format.count(pruned.length, { one: 'selected entry', other: 'selected entries' })}`,
                          title: `Remove ${Labels.format.count(pruned.length, { one: 'selected entry', other: 'selected entries' })}`,
                          confirmLabel: `Remove ${Labels.format.count(pruned.length, { one: 'selected entry', other: 'selected entries' })}`,
                          disabled: isLocked(selectedSet),
                      },
                      onEmit: { Confirmed: () => onRemove(pruned) },
                  }),
              )
            : undefined,
        SortableList(h, {
            key: 'entries-sortable',
            props: { items: entries.map(({ id }) => id) },
            onEmit: ({ from, to }) => onReorder(from, to),
            view: (sortable) =>
                h.div.children(
                    sortable.list(h.div.class('editor-sequence').attrs({ role: 'grid', 'aria-label': 'Projects and studies' })).children(
                        entries.map((item) => {
                            const title = Labels.entryTitle(item);
                            const isSelected = selectedSet.has(item.id);
                            const moved = isSelected ? selectedSet : new Set([item.id]);
                            const moveTargets = entries.map((target) => ({ value: target.id, label: Labels.entryTitle(target), disabled: moved.has(target.id) }));
                            return sortable.item({ element: h.div.class('sequence-row').attrs({ role: 'row', 'aria-label': title }).key(item.id), id: item.id }).children(
                                h.div
                                    .class('sequence-cell')
                                    .attr('role', 'gridcell')
                                    .children(
                                        Checkbox(h, {
                                            key: `select-${item.id}`,
                                            props: { checked: isSelected },
                                            onEmit: { Toggled: ({ checked }) => onToggle(item.id, checked) },
                                            view: (checkbox) => checkbox.root(h.button.class('editor-checkbox', 'sequence-checkbox').attr('aria-label', `Select ${title}`)).children(checkbox.indicator(h.span.class('checkbox-box')).children(Lucide(h, Check, { size: 14, className: 'lucide-check' }))),
                                        }),
                                        sortable
                                            .handle({ element: h.button.class('sequence-handle'), id: item.id })
                                            .attr('aria-label', `Reorder ${title}`)
                                            .children(Lucide(h, GripVertical, { size: 16, className: 'lucide-grip-vertical' })),
                                        ActionMenu(h, {
                                            key: `move-${item.id}`,
                                            props: {
                                                label: 'Move',
                                                ariaLabel: `Move ${title}`,
                                                items: moveTargets,
                                                triggerClass: 'sequence-move',
                                                positionerClass: 'popup-positioner',
                                                popupClass: 'popup-surface',
                                                itemClass: 'popup-item',
                                            },
                                            onEmit: { Picked: ({ value }) => onMove([...moved], value) },
                                        }),
                                        h.div.class('entry-row').children(
                                            Button(h, { onPress: onSelect(item.id) })
                                                .class('entry-open')
                                                .attr('aria-pressed', `${last === item.id}`)
                                                .children(title, h.span.class('meta-line').children(Labels.format.count(item.compositions.length, { one: 'composition', other: 'compositions' }))),
                                            ConfirmDialog(h, {
                                                key: `remove-${item.id}`,
                                                props: {
                                                    ...Labels.confirmation,
                                                    triggerLabel: 'Remove entry',
                                                    title: 'Remove entry',
                                                    confirmLabel: 'Remove entry',
                                                    disabled: isLocked(new Set([item.id])),
                                                },
                                                onEmit: { Confirmed: () => onRemove([item.id]) },
                                            }),
                                        ),
                                    ),
                            );
                        }),
                    ),
                    sortable.status(h.div.class('sr-only')).children(formatAnnouncement(entries, sortable.announcement)),
                ),
        }),
    );
};

const Fields = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly entry: Entry;
        readonly detailsOpen: boolean;
        readonly titleRef: Renderer.Ref<HTMLInputElement>;
        readonly onToggleDetails: (open: boolean) => Msg;
        readonly onField: (key: 'title' | 'year' | 'location' | 'description' | 'role' | 'credits', value: string) => Msg;
        readonly onKind: (kind: Entry['kind']) => Msg;
        readonly onClearCover: Msg;
    },
) => {
    const { entry, detailsOpen, titleRef, onToggleDetails, onField, onKind, onClearCover } = options;
    const textField = (key: 'title' | 'year' | 'location' | 'role' | 'credits', label: string, inputRef?: Renderer.Ref<HTMLInputElement>) =>
        Field(h, {
            key: `entry-${entry.id}-${key}`,
            props: { filled: String.isNonEmpty(entry[key] ?? '') },
            view: (field) =>
                field.root(h.div.class('field')).children(
                    field.label(h.label.class('field-label')).children(label),
                    Input(h, {
                        element: inputRef === undefined ? field.control(h.input).class('field-input') : field.control(h.input).ref(inputRef).class('field-input'),
                        props: { value: entry[key] ?? '' },
                        onUpdate: ({ value }) => onField(key, value),
                    }),
                ),
        });
    return h.details
        .class('entry-details')
        .attr('open', detailsOpen ? '' : undefined)
        .on('toggle', ({ open }) => onToggleDetails(open))
        .children(
            h.summary('Entry details'),
            h.div(
                h.div.class('field-pair').children(
                    textField('title', 'Title', titleRef),
                    Choice(h, {
                        key: `entry-${entry.id}-kind`,
                        props: { label: 'Entry type', value: entry.kind, options: Labels.literalOptions(Entry.fields.kind.literals) },
                        onEmit: { Picked: ({ id }) => (id === 'project' || id === 'study' ? onKind(id) : undefined) },
                    }),
                ),
                h.div.class('entry-fields').children(
                    h.div.class('field-pair').children(textField('year', 'Year'), textField('location', 'Location')),
                    Field(h, {
                        key: `entry-${entry.id}-description`,
                        props: { filled: String.isNonEmpty(entry.description ?? '') },
                        view: (field) =>
                            field.root(h.div.class('field')).children(
                                field.label(h.label.class('field-label')).children('Description'),
                                field
                                    .control(h.textarea)
                                    .class('field-textarea')
                                    .value(entry.description ?? '')
                                    .on('input', ({ value }) => onField('description', value)),
                            ),
                    }),
                    h.div.class('field-pair').children(textField('role', 'Role'), textField('credits', 'Credits')),
                ),
                entry.cover === undefined ? undefined : h.div.class('entry-cover').children(h.span.class('eyebrow').children(Labels.joinDetails(['Cover', entry.cover.asset.name])), Button(h, { onPress: onClearCover }).class('button', 'button-ghost').children('Clear cover')),
            ),
        );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Entries = { List, Fields } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Entries };
