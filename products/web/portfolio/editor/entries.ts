import { Reorderable } from '@rasm/web-ui/collection/reorderable';
import { Icon } from '@rasm/web-ui/icon';
import { ConfirmDialog } from '@rasm/web-ui/overlay/confirm-dialog';
import { Schema, String, Struct } from 'effect';
import type { Renderer } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Button, Field, Input } from 'effect/ui/kit';
import { Check, GripVertical } from 'lucide';
import { Choice } from '#/editor/choice';
import type { EditorState } from '#/editor/state';
import { Labels } from '#/media/labels';
import { Entry } from '#/model/portfolio';

// --- [COMPOSITION] ---------------------------------------------------------------------

const EntryList = Reorderable.of({ item: Schema.toType(Entry), key: Struct.get('id'), label: Labels.entryTitle });

const List = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly entries: readonly Entry[];
        readonly last: Entry['id'] | null;
        readonly isLocked: (keys: ReadonlySet<string>) => boolean;
        readonly onSelect: (id: Entry['id']) => Msg;
        readonly onReorder: (entries: readonly Entry[]) => Msg;
        readonly onRemove: (keys: readonly string[]) => Msg;
    },
) => {
    const { entries, last, isLocked, onSelect, onReorder, onRemove } = options;
    return EntryList(h, {
        key: 'entries-sortable',
        props: { items: entries, role: 'list', label: 'Projects and studies' },
        onEmit: { Reordered: ({ items }) => onReorder(items), Toggled: () => undefined },
        view: (list) => {
            const chosen = list.selected.map(Struct.get('id'));
            const removal = `Remove ${Labels.format.count(chosen.length, { one: 'selected entry', other: 'selected entries' })}`;
            return h.div.class('reorderable-region').children(
                chosen.length > 0
                    ? list.actions(h.div.class('actions')).children(
                          ConfirmDialog(h, {
                              key: 'bulk-remove-entries',
                              props: {
                                  ...Labels.confirmation,
                                  triggerLabel: removal,
                                  title: removal,
                                  confirmLabel: removal,
                                  disabled: isLocked(new Set(chosen)),
                              },
                              onEmit: { Confirmed: () => onRemove(chosen) },
                          }),
                      )
                    : undefined,
                list.list(h.div.class('editor-sequence')).children(
                    entries.map((item) =>
                        list.row({ element: h.div.class('sequence-row'), item }).children(
                            list.cell(h.div.class('sequence-cell')).children(
                                list.select(h.button.class('editor-checkbox', 'sequence-checkbox'), item).children(h.span.class('checkbox-box').children(Icon(h, Check, { size: 14, className: 'lucide-check' }))),
                                list.handle({ element: h.button.class('sequence-handle'), item }).children(Icon(h, GripVertical, { size: 16, className: 'lucide-grip-vertical' })),
                                h.div.class('entry-row').children(
                                    Button(h, { onPress: onSelect(item.id) })
                                        .class('entry-open')
                                        .attr('aria-pressed', `${last === item.id}`)
                                        .children(Labels.entryTitle(item), h.span.class('meta-line').children(Labels.format.count(item.compositions.length, { one: 'composition', other: 'compositions' }))),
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
                        ),
                    ),
                ),
                list.status(h.div),
            );
        },
    });
};

const Fields = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly entry: Entry;
        readonly detailsOpen: boolean;
        readonly titleRef: Renderer.Ref<HTMLInputElement>;
        readonly onToggleDetails: (open: boolean) => Msg;
        readonly onField: (key: typeof EditorState.EntryField.Type, value: string) => Msg;
        readonly onKind: (kind: Entry['kind']) => Msg;
        readonly onClearCover: Msg;
    },
) => {
    const { entry, detailsOpen, titleRef, onToggleDetails, onField, onKind, onClearCover } = options;
    const textField = (key: Exclude<typeof EditorState.EntryField.Type, 'description'>, label: string, inputRef?: Renderer.Ref<HTMLInputElement>) =>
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
                        onEmit: { Picked: ({ id }) => (Schema.is(Entry.fields.kind)(id) ? onKind(id) : undefined) },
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

const Entries = { List, Fields } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Entries };
