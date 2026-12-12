import { Reorderable } from '@rasm/web-ui/collection/reorderable';
import { Icon } from '@rasm/web-ui/display/icon';
import { Choice } from '@rasm/web-ui/form/choice';
import { Field } from '@rasm/web-ui/form/field';
import type { Overlay } from '@rasm/web-ui/overlay/host';
import { Schema, Struct } from 'effect';
import type { Command, Renderer } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { ArrowDown, ArrowUp, Check, GripVertical } from 'lucide';
import type { EditorState } from '#/editor/state';
import { Labels } from '#/model/labels';
import { Portfolio } from '#/model/portfolio';

// --- [CONSTANTS] -----------------------------------------------------------------------

const entryRemoval = Labels.confirm('Remove entry');

// --- [COMPOSITION] ---------------------------------------------------------------------

const EntryList = Reorderable.of({ item: Schema.toType(Portfolio.Entry), key: Struct.get('id'), label: Labels.entryTitle });

const KindChoice = Choice.of(Portfolio.Entry.fields.kind);

const Entries = {
    List: <Msg>(
        h: Html.H<Msg>,
        options: {
            readonly entries: readonly (typeof Portfolio.Entry)['Type'][];
            readonly last: (typeof Portfolio.Entry)['Type']['id'] | null;
            readonly isLocked: (keys: ReadonlySet<string>) => boolean;
            readonly onSelect: (id: (typeof Portfolio.Entry)['Type']['id']) => Msg;
            readonly onReorder: (entries: readonly (typeof Portfolio.Entry)['Type'][]) => Msg;
            readonly onRemove: (prompt: Command.ArgsOf<typeof Overlay.Confirm.args>, keys: readonly string[]) => Msg;
        },
    ) => {
        const { entries, last, isLocked, onSelect, onReorder, onRemove } = options;
        return EntryList(h, {
            key: 'entries-sortable',
            props: { items: entries, role: 'list', label: 'Projects and studies' },
            onEmit: { Reordered: ({ items }) => onReorder(items), Toggled: () => undefined },
            view: (list) => {
                const chosen = list.selected.map(Struct.get('id'));
                const removal = Labels.confirm(`Remove ${Labels.format.count(chosen.length, { one: 'selected entry', other: 'selected entries' })}`);
                return h.div.children(
                    chosen.length > 0
                        ? list.actions(h.div.attr('data-row', '')).children(
                              list.move(h.button.class('icon-button').attr('data-center', ''), 'earlier').children(Icon(h, { key: 'entries-earlier', props: { icon: ArrowUp } })),
                              list.move(h.button.class('icon-button').attr('data-center', ''), 'later').children(Icon(h, { key: 'entries-later', props: { icon: ArrowDown } })),
                              list.moveTo(h.select.class('sequence-position').attr('data-field-control', '')).children(list.positions.map((at) => list.position(h.option.key(`${at}`), at))),
                              Button(h, { props: { disabled: isLocked(new Set(chosen)) }, onPress: onRemove(removal, chosen) })
                                  .class('button', 'button-ghost')
                                  .children(removal.title),
                          )
                        : undefined,
                    list.list(h.div.class('editor-sequence')).children(
                        entries.map((item) =>
                            list.row({ element: h.div.class('sequence-row'), item }).children(
                                list.cell(h.div.class('sequence-cell'), item, 0).children(
                                    list.select(h.button.class('editor-checkbox', 'sequence-checkbox').attr('data-row', ''), item).children(
                                        h.span
                                            .class('checkbox-box')
                                            .attr('data-center', '')
                                            .children(Icon(h, { key: `entry-select-${item.id}`, props: { icon: Check } })),
                                    ),
                                    list.handle({ element: h.button.class('sequence-handle').attr('data-center', ''), item }).children(Icon(h, { key: `entry-handle-${item.id}`, props: { icon: GripVertical } })),
                                    h.div
                                        .class('entry-row')
                                        .attr('data-row', 'between')
                                        .children(
                                            Button(h, { onPress: onSelect(item.id) })
                                                .class('entry-open')
                                                .attr('aria-pressed', `${last === item.id}`)
                                                .children(Labels.entryTitle(item), h.span.class('meta', 'meta-line').children(Labels.format.count(item.compositions.length, { one: 'composition', other: 'compositions' }))),
                                            Button(h, { props: { disabled: isLocked(new Set([item.id])) }, onPress: onRemove(entryRemoval, [item.id]) })
                                                .class('button', 'button-ghost')
                                                .children(entryRemoval.title),
                                        ),
                                ),
                            ),
                        ),
                    ),
                    list.status(h.div),
                );
            },
        });
    },
    Fields: <Msg>(
        h: Html.H<Msg>,
        options: {
            readonly entry: (typeof Portfolio.Entry)['Type'];
            readonly detailsOpen: boolean;
            readonly titleRef: Renderer.Ref<HTMLInputElement>;
            readonly onToggleDetails: (open: boolean) => Msg;
            readonly onField: (key: typeof EditorState.EntryField.Type, value: string) => Msg;
            readonly onKind: (kind: (typeof Portfolio.Entry)['Type']['kind']) => Msg;
            readonly onClearCover: Msg;
        },
    ) => {
        const { entry, detailsOpen, titleRef, onToggleDetails, onField, onKind, onClearCover } = options;
        const textField = (key: Exclude<typeof EditorState.EntryField.Type, 'description'>, label: string, ref?: Renderer.Ref<HTMLInputElement>) =>
            Field(h, {
                key: `entry-${entry.id}-${key}`,
                props: { label, value: entry[key] ?? '', ...(ref === undefined ? {} : { ref }) },
                onEmit: { Edited: ({ value }) => onField(key, value), Left: () => undefined },
            });
        return h.details
            .class('entry-details')
            .attr('open', detailsOpen ? '' : undefined)
            .on('toggle', ({ open }) => onToggleDetails(open))
            .children(
                h.summary.class('caption').children('Entry details'),
                h.div.attr('data-stack', '').children(
                    h.div.class('field-pair').children(
                        textField('title', 'Title', titleRef),
                        KindChoice(h, {
                            key: `entry-${entry.id}-kind`,
                            props: { label: 'Entry type', value: entry.kind, options: Labels.literalOptions(Portfolio.Entry.fields.kind.literals) },
                            onEmit: { Changed: ({ value }) => onKind(value) },
                        }),
                    ),
                    h.div.attr('data-stack', '').children(
                        h.div.class('field-pair').children(textField('year', 'Year'), textField('location', 'Location')),
                        Field(h, {
                            key: `entry-${entry.id}-description`,
                            props: { label: 'Description', type: 'textarea', value: entry.description ?? '' },
                            onEmit: { Edited: ({ value }) => onField('description', value), Left: () => undefined },
                        }),
                        h.div.class('field-pair').children(textField('role', 'Role'), textField('credits', 'Credits')),
                    ),
                    entry.cover === undefined ? undefined : h.div.attr('data-row', 'between').children(h.span.class('eyebrow', 'caption').children(Labels.joinDetails(['Cover', entry.cover.asset.name])), Button(h, { onPress: onClearCover }).class('button', 'button-ghost').children('Clear cover')),
                ),
            );
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Entries };
