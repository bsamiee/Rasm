import { Collection } from '@rasm/web-ui/collection';
import { InputChoice } from '@rasm/web-ui/input/choice';
import { InputText } from '@rasm/web-ui/input/text';
import type { Localized } from '@rasm/web-ui/localization';
import { Schema } from 'effect';
import type { Renderer } from 'effect/ui';
import { Button } from 'effect/ui/kit';
import type { EditorState } from '#/editor/state';
import { Labels } from '#/model/labels';
import { Portfolio } from '#/model/portfolio';

// --- [VALUES] --------------------------------------------------------------------------

const removeConfirmation = Labels.confirm('Remove entry');

// --- [OPERATIONS] ----------------------------------------------------------------------

const EntryList = Collection.of(Schema.Struct({ id: Schema.String, title: Schema.String }), { key: 'id', title: 'title', toRecord: (entry: (typeof Portfolio.Entry)['Type']) => ({ id: entry.id, title: Portfolio.Entry.label(entry) }) });

const Entries = {
    List: <Msg>(
        h: Localized<Msg>,
        options: {
            readonly entries: readonly (typeof Portfolio.Entry)['Type'][];
            readonly lastOpenedId: (typeof Portfolio.Entry)['Type']['id'] | null;
            readonly rowRef: Renderer.Ref<HTMLButtonElement>;
            readonly isLocked: (keys: ReadonlySet<string>) => boolean;
            readonly onSelect: (id: (typeof Portfolio.Entry)['Type']['id']) => Msg;
            readonly onReorder: (entries: readonly (typeof Portfolio.Entry)['Type'][]) => Msg;
            readonly onRemove: (prompt: ReturnType<typeof Labels.confirm>, keys: readonly string[]) => Msg;
        },
    ) => {
        const { entries, lastOpenedId, rowRef, isLocked, onSelect, onReorder, onRemove } = options;
        return h.div.class('editor-sequence').children(
            EntryList(h, {
                key: 'entries',
                label: 'Projects and studies',
                items: entries,
                onMove: ({ items }) => onReorder(items),
                actions: (_, { ids }) => {
                    const removal = Labels.confirm(`Remove ${Labels.format.count(ids.size, { one: 'selected entry', other: 'selected entries' })}`);
                    return Button(h, { props: { disabled: isLocked(ids) }, onPress: onRemove(removal, [...ids]) })
                        .class('button', 'button-ghost')
                        .children(removal.title);
                },
                item: (entry) =>
                    h.div
                        .class('entry-row')
                        .attr('data-row', 'between')
                        .children(
                            Button(h, { element: h.button.ref(rowRef.at(entry.id)), onPress: onSelect(entry.id) })
                                .class('entry-open')
                                .attr('aria-pressed', `${lastOpenedId === entry.id}`)
                                .children(Portfolio.Entry.label(entry), h.span.class('meta', 'meta-line').children(Labels.format.count(entry.compositions.length, { one: 'composition', other: 'compositions' }))),
                            Button(h, { props: { disabled: isLocked(new Set([entry.id])) }, onPress: onRemove(removeConfirmation, [entry.id]) })
                                .class('button', 'button-ghost')
                                .children(removeConfirmation.title),
                        ),
                empty: { label: 'Create a project or study to add files' },
            }),
        );
    },
    Fields: <Msg>(
        h: Localized<Msg>,
        options: {
            readonly entry: (typeof Portfolio.Entry)['Type'];
            readonly detailsOpen: boolean;
            readonly onToggleDetails: (open: boolean) => Msg;
            readonly onField: (key: typeof EditorState.EntryField.Type, value: string) => Msg;
            readonly onKind: (kind: (typeof Portfolio.Entry)['Type']['kind']) => Msg;
            readonly onClearCover: Msg;
        },
    ) => {
        const { entry, detailsOpen, onToggleDetails, onField, onKind, onClearCover } = options;
        const textField = (key: Exclude<typeof EditorState.EntryField.Type, 'description'>, label: string) => InputText(h, { key: `entry-${entry.id}-${key}`, label, value: entry[key] ?? '', path: [key], onUpdate: (value) => onField(key, value) });
        return h.details
            .class('entry-details')
            .attr('open', detailsOpen ? '' : undefined)
            .on('toggle', ({ open }) => onToggleDetails(open))
            .children(
                h.summary.class('caption').children('Entry details'),
                h.div
                    .attr('data-stack', '')
                    .children(
                        h.div.class('field-pair').children(textField('title', 'Title'), InputChoice(h, { key: `entry-${entry.id}-kind`, label: 'Entry type', value: entry.kind, options: Labels.literalOptions(Portfolio.Entry.fields.kind.literals), onCommit: onKind })),
                        h.div
                            .attr('data-stack', '')
                            .children(
                                h.div.class('field-pair').children(textField('year', 'Year'), textField('location', 'Location')),
                                InputText(h, { key: `entry-${entry.id}-description`, label: 'Description', rows: 3, value: entry.description ?? '', path: ['description'], onUpdate: (value) => onField('description', value) }),
                                h.div.class('field-pair').children(textField('role', 'Role'), textField('credits', 'Credits')),
                            ),
                        entry.cover === undefined ? undefined : h.div.attr('data-row', 'between').children(h.span.class('eyebrow', 'caption').children(Labels.joinDetails(['Cover', entry.cover.asset.name])), Button(h, { onPress: onClearCover }).class('button', 'button-ghost').children('Clear cover')),
                    ),
            );
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Entries };
