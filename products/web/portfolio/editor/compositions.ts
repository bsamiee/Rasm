import { ActionMenu } from '@rasm/web-ui/actions/menu';
import { Collection } from '@rasm/web-ui/collection';
import { InputChoice } from '@rasm/web-ui/input/choice';
import type { Localized } from '@rasm/web-ui/localized';
import { Array, Option, Schema } from 'effect';
import type { Renderer } from 'effect/ui';
import { Button } from 'effect/ui/kit';
import { EditorMessage } from '#/editor/message';
import { PlacementFields } from '#/editor/placement-fields';
import { CompositionGrid } from '#/media/composition-grid';
import type { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import { Placement } from '#/model/placement';
import { Portfolio } from '#/model/portfolio';

// --- [VALUES] --------------------------------------------------------------------------

const removeConfirmation = Labels.confirm('Remove composition');

// --- [OPERATIONS] ----------------------------------------------------------------------

const CompositionList = Collection.of(Schema.Struct({ id: Schema.String, title: Schema.String }), { key: 'id', title: 'title', toRecord: (composition: (typeof Portfolio.Composition)['Type']) => ({ id: composition.id, title: Portfolio.Composition.label(composition) }) });

const Compositions = (
    h: Localized<typeof EditorMessage.Type>,
    options: { readonly assets: typeof Asset.Library.Service; readonly entry: (typeof Portfolio.Entry)['Type']; readonly selectedId: (typeof Portfolio.Composition)['Type']['id'] | null; readonly sequenceOpen: boolean; readonly editorRef: Renderer.Ref<HTMLDivElement> },
) => {
    const { assets, entry, selectedId, sequenceOpen, editorRef } = options;
    const item = Array.findFirst(entry.compositions, (candidate) => candidate.id === selectedId).pipe(Option.orElse(() => Array.head(entry.compositions)));
    const entryId = entry.id;
    const replaceItem = (composition: typeof Portfolio.Composition.Type) => EditorMessage.UpdatedComposition({ entryId, composition });
    const remove = (prompt: ReturnType<typeof Labels.confirm>, keys: ReadonlySet<string>) => EditorMessage.RequestedConfirmation({ prompt, action: EditorMessage.RemovedCompositions({ entryId, keys }) });
    return [
        h.div.attr('data-row', '').children(
            h.h3.class('sequence-heading', 'heading').children('Sequence ', h.span.class('hint').children(Labels.format.count(entry.compositions.length, { one: 'composition', other: 'compositions' }))),
            Button(h, { onPress: EditorMessage.SetUploadDestination({ destination: { _tag: 'Entry', id: entryId } }) })
                .class('button', 'button-outline')
                .children('Add files'),
            Button(h, { onPress: EditorMessage.OpenedPicker({ entryId, assetId: null }) })
                .class('button', 'button-ghost')
                .children('Add from library'),
            Button(h, { onPress: EditorMessage.ToggledSequence() })
                .class('button', 'button-outline', 'sequence-toggle')
                .attrs({ 'aria-expanded': `${sequenceOpen}`, 'aria-label': 'Choose composition' })
                .children(sequenceOpen ? 'Close' : 'Choose'),
        ),
        h.div.class('sequence-layout').children(
            h.div
                .class('editor-sequence')
                .attr('data-open', sequenceOpen ? '' : undefined)
                .children(
                    CompositionList(h, {
                        key: `compositions-${entry.id}`,
                        label: `${Portfolio.Entry.label(entry)} compositions`,
                        items: entry.compositions,
                        onMove: ({ items }) => EditorMessage.ReorderedCompositions({ entryId, compositions: items }),
                        actions: (_, { ids }) => {
                            const removal = Labels.confirm(`Remove ${Labels.format.count(ids.size, { one: 'selected composition', other: 'selected compositions' })}`);
                            return Button(h, { onPress: remove(removal, ids) })
                                .class('button', 'button-ghost')
                                .children(removal.title);
                        },
                        item: (candidate) =>
                            Button(h, { onPress: EditorMessage.SelectedComposition({ entryId, compositionId: candidate.id }) })
                                .class('sequence-item', 'caption')
                                .attr('aria-pressed', `${Option.exists(item, ({ id }) => id === candidate.id)}`)
                                .children(candidate.items.every((placement) => placement.kind === 'image') ? h.div.attr('inert', '').children(CompositionGrid(h, { active: false, composition: candidate, presentation: 'thumbnail' })) : undefined, Portfolio.Composition.label(candidate)),
                        empty: { label: 'Add files to start a sequence' },
                    }),
                ),
            Option.match(item, {
                onNone: () => undefined,
                onSome: (current) => {
                    const [first, second] = current.items;
                    const fields = (slot: string, placement: typeof Placement.Type, nextItems: (next: typeof Placement.Type) => (typeof Portfolio.Composition)['Type']['items']) =>
                        PlacementFields(h, {
                            prefix: `comp-${current.id}-${slot}`,
                            assets,
                            value: placement,
                            onChange: (next) => replaceItem({ ...current, items: nextItems(next) }),
                            children: h.div.attr('data-row', '').children(
                                Button(h, { onPress: EditorMessage.SetHero({ placement }) })
                                    .class('button', 'button-outline')
                                    .children('Use as hero'),
                                Button(h, { onPress: EditorMessage.SetEntryCover({ entryId, placement }) })
                                    .class('button', 'button-outline')
                                    .children('Use as cover'),
                            ),
                        });
                    const pairCandidates = entry.compositions.filter((pair) => pair.id !== current.id && pair.items.length === 1);
                    return h.div
                        .key(current.id)
                        .ref(editorRef)
                        .class('composition-editor')
                        .attrs({ 'data-stack': '', tabindex: '-1' })
                        .children(
                            CompositionGrid(h, { active: true, composition: current, presentation: 'preview' }),
                            h.div
                                .class('field-pair')
                                .children(
                                    InputChoice(h, { key: `scale-${current.id}`, label: 'Scale', value: current.scale, options: Labels.literalOptions(Portfolio.Composition.Scale.literals), onCommit: (scale) => replaceItem({ ...current, scale }) }),
                                    InputChoice(h, { key: `align-${current.id}`, label: 'Alignment', value: current.align, options: Labels.literalOptions(Portfolio.Composition.Alignment.literals), onCommit: (align) => replaceItem({ ...current, align }) }),
                                ),
                            fields('first', first, (next) => (second === undefined ? [next] : [next, second])),
                            second === undefined ? undefined : fields('second', second, (next) => [first, next]),
                            h.div.attr('data-row', '').children(
                                second === undefined
                                    ? Array.match(pairCandidates, {
                                          onEmpty: () => undefined,
                                          onNonEmpty: (pairs) =>
                                              ActionMenu(h, {
                                                  key: `pair-${current.id}`,
                                                  label: 'Pair with',
                                                  trigger: h.button.class('button', 'button-outline').children('Pair with'),
                                                  actions: pairs.map((pair) => ({ id: pair.id, label: Placement.title(pair.items[0]), message: EditorMessage.PairedCompositions({ entryId, compositionId: current.id, second: pair.id }) })),
                                              }),
                                      })
                                    : [
                                          Button(h, { onPress: replaceItem({ ...current, items: [second, first] }) })
                                              .class('button', 'button-outline')
                                              .children('Swap order'),
                                          Button(h, { onPress: EditorMessage.RequestedUnpair({ entryId, compositionId: current.id }) })
                                              .class('button', 'button-outline')
                                              .children('Unpair'),
                                      ],
                                Button(h, { onPress: remove(removeConfirmation, new Set([current.id])) })
                                    .class('button', 'button-ghost')
                                    .children(removeConfirmation.title),
                            ),
                        );
                },
            }),
        ),
    ];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Compositions };
