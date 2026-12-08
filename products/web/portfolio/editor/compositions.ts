import { Icon } from '@rasm/web-ui/icon';
import { ActionMenu } from '@rasm/web-ui/interaction/action-menu';
import { ConfirmDialog } from '@rasm/web-ui/interaction/confirm-dialog';
import { Reorderable } from '@rasm/web-ui/interaction/reorderable';
import { Array, Option, Schema } from 'effect';
import { SecureRandom } from 'effect/crypto';
import type { Renderer } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Button, Checkbox, SortableList } from 'effect/ui/kit';
import { Check, GripVertical } from 'lucide';
import { Choice } from '#/editor/choice';
import { PlacementFields } from '#/editor/placement-fields';
import { CompositionGrid } from '#/media/composition-grid';
import { Labels } from '#/media/labels';
import type { Asset } from '#/model/asset';
import type { Placement } from '#/model/placement';
import { Composition, type Entry } from '#/model/portfolio';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Compositions = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly assets: typeof Asset.Library.Service;
        readonly entry: Entry;
        readonly selected: Composition['id'] | null;
        readonly selectedIds: readonly string[];
        readonly choosing: boolean;
        readonly editorRef: Renderer.Ref<HTMLDivElement>;
        readonly onToggleChoosing: Msg;
        readonly onSelect: (id: Composition['id']) => Msg;
        readonly onUpload: Msg;
        readonly onPlace: Msg;
        readonly onToggle: (id: string, checked: boolean) => Msg;
        readonly onReorder: (from: number, to: number) => Msg;
        readonly onMove: (movedIds: readonly string[], targetId: string) => Msg;
        readonly onUpdateCompositions: (next: readonly Composition[]) => Msg;
        readonly onUseHero: (placement: typeof Placement.Type) => Msg;
        readonly onUseCover: (placement: typeof Placement.Type) => Msg;
    },
) => {
    const { assets, entry, selected, selectedIds, choosing, editorRef, onToggleChoosing, onSelect, onUpload, onPlace, onToggle, onReorder, onMove, onUpdateCompositions, onUseHero, onUseCover } = options;
    const item = Array.findFirst(entry.compositions, (candidate) => selected !== null && candidate.id === selected).pipe(Option.orElse(() => Array.head(entry.compositions)));
    const pruned = Reorderable.pruneSelection(selectedIds, entry.compositions);
    const selectedSet = new Set(pruned);
    const removal = `Remove ${Labels.format.count(pruned.length, { one: 'selected composition', other: 'selected compositions' })}`;
    const replaceItem = (targetId: Composition['id'], ...values: readonly Composition[]) => onUpdateCompositions(Array.flatMap(entry.compositions, (candidate) => (candidate.id === targetId ? values : [candidate])));
    return [
        h.div.class('actions').children(
            h.h3.class('sequence-heading').children('Sequence ', h.span(Labels.format.count(entry.compositions.length, { one: 'composition', other: 'compositions' }))),
            Button(h, { onPress: onUpload }).class('button', 'button-outline').children('Add files'),
            Button(h, { onPress: onPlace }).class('button', 'button-ghost').children('Add from library'),
            Button(h, { onPress: onToggleChoosing })
                .class('button', 'button-outline', 'sequence-toggle')
                .attrs({ 'aria-expanded': `${choosing}`, 'aria-label': 'Choose composition' })
                .children(choosing ? 'Close' : 'Choose'),
        ),
        h.div.class('sequence-layout').children(
            h.div.attr('data-open', choosing ? '' : undefined).children(
                pruned.length > 0
                    ? h.div.class('actions').children(
                          ConfirmDialog(h, {
                              key: 'bulk-remove-compositions',
                              props: {
                                  ...Labels.confirmation,
                                  triggerLabel: removal,
                                  title: removal,
                                  confirmLabel: removal,
                              },
                              onEmit: { Confirmed: () => onUpdateCompositions(entry.compositions.filter((candidate) => !selectedSet.has(candidate.id))) },
                          }),
                      )
                    : undefined,
                SortableList(h, {
                    key: `compositions-${entry.id}`,
                    props: { items: entry.compositions.map(({ id }) => id) },
                    onEmit: ({ from, to }) => onReorder(from, to),
                    view: (sortable) =>
                        h.div.children(
                            sortable.list(h.div.class('editor-sequence').attrs({ role: 'grid', 'aria-label': `${Labels.entryTitle(entry)} compositions` })).children(
                                entry.compositions.map((candidate) => {
                                    const label = Labels.compositionLabel(candidate);
                                    const isSelected = selectedSet.has(candidate.id);
                                    const moved = isSelected ? selectedSet : new Set([candidate.id]);
                                    const moveTargets = entry.compositions.map((target) => ({ value: target.id, label: Labels.compositionLabel(target), disabled: moved.has(target.id) }));
                                    return sortable.item({ element: h.div.class('sequence-row').attrs({ role: 'row', 'aria-label': label }).key(candidate.id), id: candidate.id }).children(
                                        h.div
                                            .class('sequence-cell')
                                            .attr('role', 'gridcell')
                                            .children(
                                                Checkbox(h, {
                                                    key: `select-comp-${candidate.id}`,
                                                    props: { checked: isSelected },
                                                    onEmit: { Toggled: ({ checked }) => onToggle(candidate.id, checked) },
                                                    view: (checkbox) => checkbox.root(h.button.class('editor-checkbox', 'sequence-checkbox').attr('aria-label', `Select ${label}`)).children(checkbox.indicator(h.span.class('checkbox-box')).children(Icon(h, Check, { size: 14, className: 'lucide-check' }))),
                                                }),
                                                sortable
                                                    .handle({ element: h.button.class('sequence-handle'), id: candidate.id })
                                                    .attr('aria-label', `Reorder ${label}`)
                                                    .children(Icon(h, GripVertical, { size: 16, className: 'lucide-grip-vertical' })),
                                                ActionMenu(h, {
                                                    key: `move-comp-${candidate.id}`,
                                                    props: {
                                                        label: 'Move',
                                                        ariaLabel: `Move ${label}`,
                                                        items: moveTargets,
                                                    },
                                                    onEmit: { Picked: ({ value }) => onMove([...moved], value) },
                                                }),
                                                Button(h, { onPress: onSelect(candidate.id) })
                                                    .class('sequence-item')
                                                    .attr('aria-pressed', `${Option.exists(item, ({ id }) => id === candidate.id)}`)
                                                    .children(candidate.items.every((placement) => placement.kind === 'image') ? h.div.attr('inert', '').children(CompositionGrid(h, { active: false, composition: candidate, presentation: 'thumbnail', renderMedia: true })) : undefined, label),
                                            ),
                                    );
                                }),
                            ),
                            sortable.status(h.div.class('sr-only')).children(Reorderable.formatAnnouncement(entry.compositions, Labels.compositionLabel, sortable.announcement)),
                        ),
                }),
            ),
            Option.match(item, {
                onNone: () => undefined,
                onSome: (current) => {
                    const [first, second] = current.items;
                    const fields = (slot: string, placement: Composition['items'][number], nextItems: (next: Composition['items'][number]) => Composition['items']) =>
                        PlacementFields(h, {
                            prefix: `comp-${current.id}-${slot}`,
                            assets,
                            value: placement,
                            onChange: (next) => replaceItem(current.id, { ...current, items: nextItems(next) }),
                            children: h.div.class('actions').children(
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
                        .attr('tabindex', '-1')
                        .children(
                            CompositionGrid(h, { active: true, composition: current, presentation: 'preview', renderMedia: true }),
                            h.div.class('field-pair').children(
                                Choice(h, {
                                    key: `scale-${current.id}`,
                                    props: { label: 'Scale', value: current.scale, options: Labels.literalOptions(Composition.Scale.literals) },
                                    onEmit: {
                                        Picked: ({ id }) => (Schema.is(Composition.Scale)(id) ? replaceItem(current.id, { ...current, scale: id }) : undefined),
                                    },
                                }),
                                Choice(h, {
                                    key: `align-${current.id}`,
                                    props: { label: 'Alignment', value: current.align, options: Labels.literalOptions(Composition.Alignment.literals) },
                                    onEmit: {
                                        Picked: ({ id }) => (Schema.is(Composition.Alignment)(id) ? replaceItem(current.id, { ...current, align: id }) : undefined),
                                    },
                                }),
                            ),
                            fields('first', first, (next) => (second === undefined ? [next] : [next, second])),
                            second === undefined ? undefined : fields('second', second, (next) => [first, next]),
                            h.div.class('actions').children(
                                second === undefined
                                    ? ActionMenu(h, {
                                          key: `pair-${current.id}`,
                                          props: {
                                              label: 'Pair with',
                                              items: pairCandidates.map((pair) => ({ value: pair.id, label: Labels.placementTitle(pair.items[0]) })),
                                          },
                                          onEmit: {
                                              Picked: ({ value }) => {
                                                  const pair = pairCandidates.find((candidate) => candidate.id === value);
                                                  return pair === undefined ? undefined : onUpdateCompositions(entry.compositions.filter((candidate) => candidate.id !== pair.id).map((candidate) => (candidate.id === current.id ? { ...candidate, items: [first, pair.items[0]] } : candidate)));
                                              },
                                          },
                                      })
                                    : [
                                          Button(h, { onPress: replaceItem(current.id, { ...current, items: [second, first] }) })
                                              .class('button', 'button-outline')
                                              .children('Swap order'),
                                          Button(h, {
                                              onPress: replaceItem(current.id, { ...current, items: [first] }, { ...current, id: Composition.fields.id.make(SecureRandom.uuidV7Unsafe()), items: [second] }),
                                          })
                                              .class('button', 'button-outline')
                                              .children('Unpair'),
                                      ],
                                ConfirmDialog(h, {
                                    key: `remove-comp-${current.id}`,
                                    props: {
                                        ...Labels.confirmation,
                                        triggerLabel: 'Remove composition',
                                        title: 'Remove composition',
                                        confirmLabel: 'Remove composition',
                                    },
                                    onEmit: { Confirmed: () => replaceItem(current.id) },
                                }),
                            ),
                        );
                },
            }),
        ),
    ];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Compositions };
