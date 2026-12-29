import { Collection } from '@rasm/web-ui/collection';
import { InputChoice } from '@rasm/web-ui/input/choice';
import { InputText } from '@rasm/web-ui/input/text';
import type { Localized } from '@rasm/web-ui/localized';
import { Schema, String } from 'effect';
import type { Renderer } from 'effect/ui';
import { Button } from 'effect/ui/kit';
import { EditorMessage } from '#/editor/message';
import type { EditorState } from '#/editor/state';
import { Labels } from '#/model/labels';
import { Portfolio } from '#/model/portfolio';

// --- [VALUES] --------------------------------------------------------------------------

const removeConfirmation = Labels.confirm('Remove entry');

// --- [OPERATIONS] ----------------------------------------------------------------------

const EntryList = Collection.of(Schema.Struct({ id: Schema.String, title: Schema.String }), { key: 'id', title: 'title', toRecord: (entry: (typeof Portfolio.Entry)['Type']) => ({ id: entry.id, title: Portfolio.Entry.label(entry) }) });

const Entries = {
    List: (h: Localized<typeof EditorMessage.Type>, options: { readonly entries: readonly (typeof Portfolio.Entry)['Type'][]; readonly lastOpenedId: (typeof Portfolio.Entry)['Type']['id'] | null; readonly rowRef: Renderer.Ref<HTMLButtonElement>; readonly locked: ReadonlySet<string> }) => {
        const { entries, lastOpenedId, rowRef, locked } = options;
        return h.div.class('editor-sequence').children(
            EntryList(h, {
                key: 'entries',
                label: 'Projects and studies',
                items: entries,
                onMove: ({ items }) => EditorMessage.ReorderedEntries({ entries: items }),
                actions: (_, { ids }) => {
                    const removal = Labels.confirm(`Remove ${Labels.format.count(ids.size, { one: 'selected entry', other: 'selected entries' })}`);
                    return Button(h, { props: { disabled: !locked.isDisjointFrom(ids) }, onPress: EditorMessage.RequestedConfirmation({ prompt: removal, action: EditorMessage.RemovedEntries({ keys: ids }) }) })
                        .class('button', 'button-ghost')
                        .children(removal.title);
                },
                item: (entry) =>
                    h.div
                        .class('entry-row')
                        .attr('data-row', 'between')
                        .children(
                            Button(h, { element: h.button.ref(rowRef.at(entry.id)), onPress: EditorMessage.OpenedEntry({ entryId: entry.id }) })
                                .class('entry-open')
                                .attr('aria-pressed', `${lastOpenedId === entry.id}`)
                                .children(Portfolio.Entry.label(entry), h.span.class('meta', 'meta-line').children(Labels.format.count(entry.compositions.length, { one: 'composition', other: 'compositions' }))),
                            Button(h, { props: { disabled: locked.has(entry.id) }, onPress: EditorMessage.RequestedConfirmation({ prompt: removeConfirmation, action: EditorMessage.RemovedEntries({ keys: new Set([entry.id]) }) }) })
                                .class('button', 'button-ghost')
                                .children(removeConfirmation.title),
                        ),
                empty: { label: 'Create a project or study to add files' },
            }),
        );
    },
    Fields: (h: Localized<typeof EditorMessage.Type>, options: { readonly entry: (typeof Portfolio.Entry)['Type']; readonly detailsOpen: boolean }) => {
        const { entry, detailsOpen } = options;
        const textField = (key: typeof EditorState.EntryField.Type) =>
            InputText(h, { key: `entry-${entry.id}-${key}`, label: String.capitalize(key), ...(key === 'description' && { rows: 3 }), value: entry[key] ?? '', path: [key], onUpdate: (value) => EditorMessage.UpdatedEntryField({ entryId: entry.id, key, value }) });
        return h.details
            .class('entry-fields')
            .attr('open', detailsOpen ? '' : undefined)
            .on('toggle', ({ open }) => EditorMessage.ToggledEntryDetails({ open }))
            .children(
                h.summary.class('caption').children('Entry details'),
                h.div.attr('data-stack', '').children(
                    h.div.class('field-pair').children(textField('title'), InputChoice(h, { key: `entry-${entry.id}-kind`, label: 'Entry type', value: entry.kind, options: Labels.literalOptions(Portfolio.Entry.fields.kind.literals), onCommit: (kind) => EditorMessage.UpdatedEntryKind({ entryId: entry.id, kind }) })),
                    h.div.attr('data-stack', '').children(h.div.class('field-pair').children(textField('year'), textField('location')), textField('description'), h.div.class('field-pair').children(textField('role'), textField('credits'))),
                    entry.cover === undefined
                        ? undefined
                        : h.div.attr('data-row', 'between').children(
                              h.span.class('eyebrow', 'caption').children(Labels.joinDetails(['Cover', entry.cover.asset.name])),
                              Button(h, { onPress: EditorMessage.SetEntryCover({ entryId: entry.id, placement: null }) })
                                  .class('button', 'button-ghost')
                                  .children('Clear cover'),
                          ),
                ),
            );
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Entries };
