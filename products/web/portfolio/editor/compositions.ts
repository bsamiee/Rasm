import { ActionMenu } from '@rasm/web-ui/actions/menu';
import { Collection } from '@rasm/web-ui/collection';
import { InputChoice } from '@rasm/web-ui/input/choice';
import type { Localized } from '@rasm/web-ui/localization';
import { Array, Option, Schema } from 'effect';
import type { Renderer } from 'effect/ui';
import { Button } from 'effect/ui/kit';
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

const Compositions = <Msg>(
    h: Localized<Msg>,
    options: {
        readonly assets: typeof Asset.Library.Service;
        readonly entry: (typeof Portfolio.Entry)['Type'];
        readonly selectedId: (typeof Portfolio.Composition)['Type']['id'] | null;
        readonly sequenceOpen: boolean;
        readonly editorRef: Renderer.Ref<HTMLDivElement>;
        readonly onToggleSequence: Msg;
        readonly onSelect: (id: (typeof Portfolio.Composition)['Type']['id']) => Msg;
        readonly onUpload: Msg;
        readonly onAddFromLibrary: Msg;
        readonly onUnpair: (id: (typeof Portfolio.Composition)['Type']['id']) => Msg;
        readonly onUpdateCompositions: (next: readonly (typeof Portfolio.Composition)['Type'][]) => Msg;
        readonly onRemove: (prompt: ReturnType<typeof Labels.confirm>, next: readonly (typeof Portfolio.Composition)['Type'][]) => Msg;
        readonly onUseHero: (placement: typeof Placement.Type) => Msg;
        readonly onUseCover: (placement: typeof Placement.Type) => Msg;
    },
) => {
    const { assets, entry, selectedId, sequenceOpen, editorRef, onToggleSequence, onSelect, onUpload, onAddFromLibrary, onUnpair, onUpdateCompositions, onRemove, onUseHero, onUseCover } = options;
    const item = Array.findFirst(entry.compositions, (candidate) => selectedId !== null && candidate.id === selectedId).pipe(Option.orElse(() => Array.head(entry.compositions)));
    const replaceItem = (targetId: (typeof Portfolio.Composition)['Type']['id'], value: (typeof Portfolio.Composition)['Type']) => onUpdateCompositions(entry.compositions.map((candidate) => (candidate.id === targetId ? value : candidate)));
    const remaining = (removed: ReadonlySet<string>) => entry.compositions.filter((candidate) => !removed.has(candidate.id));
    return [
        h.div.attr('data-row', '').children(
            h.h3.class('sequence-heading', 'heading').children('Sequence ', h.span.class('hint').children(Labels.format.count(entry.compositions.length, { one: 'composition', other: 'compositions' }))),
            Button(h, { onPress: onUpload }).class('button', 'button-outline').children('Add files'),
            Button(h, { onPress: onAddFromLibrary }).class('button', 'button-ghost').children('Add from library'),
            Button(h, { onPress: onToggleSequence })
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
                        onMove: ({ items }) => onUpdateCompositions(items),
                        actions: (_, { ids }) => {
                            const removal = Labels.confirm(`Remove ${Labels.format.count(ids.size, { one: 'selected composition', other: 'selected compositions' })}`);
                            return Button(h, { onPress: onRemove(removal, remaining(ids)) })
                                .class('button', 'button-ghost')
                                .children(removal.title);
                        },
                        item: (candidate) =>
                            Button(h, { onPress: onSelect(candidate.id) })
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
                    const fields = (slot: string, placement: (typeof Portfolio.Composition)['Type']['items'][number], nextItems: (next: (typeof Portfolio.Composition)['Type']['items'][number]) => (typeof Portfolio.Composition)['Type']['items']) =>
                        PlacementFields(h, {
                            prefix: `comp-${current.id}-${slot}`,
                            assets,
                            value: placement,
                            onChange: (next) => replaceItem(current.id, { ...current, items: nextItems(next) }),
                            children: h.div.attr('data-row', '').children(
                                Button(h, { onPress: onUseHero(placement) })
                                    .class('button', 'button-outline')
                                    .children('Use as hero'),
                                Button(h, { onPress: onUseCover(placement) })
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
                                    InputChoice(h, { key: `scale-${current.id}`, label: 'Scale', value: current.scale, options: Labels.literalOptions(Portfolio.Composition.Scale.literals), onCommit: (scale) => replaceItem(current.id, { ...current, scale }) }),
                                    InputChoice(h, { key: `align-${current.id}`, label: 'Alignment', value: current.align, options: Labels.literalOptions(Portfolio.Composition.Alignment.literals), onCommit: (align) => replaceItem(current.id, { ...current, align }) }),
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
                                                  actions: pairs.map((pair) => ({
                                                      id: pair.id,
                                                      label: Placement.title(pair.items[0]),
                                                      message: onUpdateCompositions(entry.compositions.flatMap((candidate) => (candidate.id === pair.id ? [] : [candidate.id === current.id ? { ...candidate, items: [first, pair.items[0]] as const } : candidate]))),
                                                  })),
                                              }),
                                      })
                                    : [
                                          Button(h, { onPress: replaceItem(current.id, { ...current, items: [second, first] }) })
                                              .class('button', 'button-outline')
                                              .children('Swap order'),
                                          Button(h, { onPress: onUnpair(current.id) })
                                              .class('button', 'button-outline')
                                              .children('Unpair'),
                                      ],
                                Button(h, { onPress: onRemove(removeConfirmation, remaining(new Set([current.id]))) })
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
