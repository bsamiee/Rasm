import { ActionMenu } from '@rasm/web-ui/collection/action-menu';
import { Reorderable } from '@rasm/web-ui/collection/reorderable';
import { Icon } from '@rasm/web-ui/display/icon';
import { Choice } from '@rasm/web-ui/form/choice';
import type { Overlay } from '@rasm/web-ui/overlay/host';
import { Array, Option, Schema, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import type { Command, Renderer } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { ArrowDown, ArrowUp, Check, GripVertical } from 'lucide';
import { PlacementFields } from '#/editor/placement-fields';
import { CompositionGrid } from '#/media/composition-grid';
import type { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import type { Placement } from '#/model/placement';
import { Portfolio } from '#/model/portfolio';

// --- [CONSTANTS] -----------------------------------------------------------------------

const compositionRemoval = Labels.confirm('Remove composition');

// --- [COMPOSITION] ---------------------------------------------------------------------

const CompositionList = Reorderable.of({ item: Schema.toType(Portfolio.Composition), key: Struct.get('id'), label: Labels.compositionLabel });

const PairMenu = ActionMenu.of(Schema.toType(Portfolio.Composition));

const ScaleChoice = Choice.of(Portfolio.Composition.Scale);

const AlignmentChoice = Choice.of(Portfolio.Composition.Alignment);

const Compositions = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly assets: typeof Asset.Library.Service;
        readonly entry: (typeof Portfolio.Entry)['Type'];
        readonly selected: (typeof Portfolio.Composition)['Type']['id'] | null;
        readonly choosing: boolean;
        readonly editorRef: Renderer.Ref<HTMLDivElement>;
        readonly onToggleChoosing: Msg;
        readonly onSelect: (id: (typeof Portfolio.Composition)['Type']['id']) => Msg;
        readonly onUpload: Msg;
        readonly onPlace: Msg;
        readonly onUpdateCompositions: (next: readonly (typeof Portfolio.Composition)['Type'][]) => Msg;
        readonly onRemove: (prompt: Command.ArgsOf<typeof Overlay.Confirm.args>, next: readonly (typeof Portfolio.Composition)['Type'][]) => Msg;
        readonly onUseHero: (placement: typeof Placement.Type) => Msg;
        readonly onUseCover: (placement: typeof Placement.Type) => Msg;
    },
) => {
    const { assets, entry, selected, choosing, editorRef, onToggleChoosing, onSelect, onUpload, onPlace, onUpdateCompositions, onRemove, onUseHero, onUseCover } = options;
    const item = Array.findFirst(entry.compositions, (candidate) => selected !== null && candidate.id === selected).pipe(Option.orElse(() => Array.head(entry.compositions)));
    const replaceItem = (targetId: (typeof Portfolio.Composition)['Type']['id'], ...values: readonly (typeof Portfolio.Composition)['Type'][]) => onUpdateCompositions(Array.flatMap(entry.compositions, (candidate) => (candidate.id === targetId ? values : [candidate])));
    const remaining = (removed: ReadonlySet<(typeof Portfolio.Composition)['Type']['id']>) => entry.compositions.filter((candidate) => !removed.has(candidate.id));
    return [
        h.div.attr('data-row', '').children(
            h.h3.class('sequence-heading', 'heading').children('Sequence ', h.span.class('hint').children(Labels.format.count(entry.compositions.length, { one: 'composition', other: 'compositions' }))),
            Button(h, { onPress: onUpload }).class('button', 'button-outline').children('Add files'),
            Button(h, { onPress: onPlace }).class('button', 'button-ghost').children('Add from library'),
            Button(h, { onPress: onToggleChoosing })
                .class('button', 'button-outline', 'sequence-toggle')
                .attrs({ 'aria-expanded': `${choosing}`, 'aria-label': 'Choose composition' })
                .children(choosing ? 'Close' : 'Choose'),
        ),
        h.div.class('sequence-layout').children(
            CompositionList(h, {
                key: `compositions-${entry.id}`,
                props: { items: entry.compositions, role: 'list', label: `${Labels.entryTitle(entry)} compositions` },
                onEmit: { Reordered: ({ items }) => onUpdateCompositions(items), Toggled: () => undefined },
                view: (list) => {
                    const chosen = new Set(list.selected.map(Struct.get('id')));
                    const removal = Labels.confirm(`Remove ${Labels.format.count(chosen.size, { one: 'selected composition', other: 'selected compositions' })}`);
                    return h.div.attr('data-open', choosing ? '' : undefined).children(
                        chosen.size > 0
                            ? list.actions(h.div.attr('data-row', '')).children(
                                  list.move(h.button.class('icon-button').attr('data-center', ''), 'earlier').children(Icon(h, { key: 'compositions-earlier', props: { icon: ArrowUp } })),
                                  list.move(h.button.class('icon-button').attr('data-center', ''), 'later').children(Icon(h, { key: 'compositions-later', props: { icon: ArrowDown } })),
                                  list.moveTo(h.select.class('sequence-position').attr('data-field-control', '')).children(list.positions.map((at) => list.position(h.option.key(`${at}`), at))),
                                  Button(h, { onPress: onRemove(removal, remaining(chosen)) })
                                      .class('button', 'button-ghost')
                                      .children(removal.title),
                              )
                            : undefined,
                        list.list(h.div.class('editor-sequence')).children(
                            entry.compositions.map((candidate) =>
                                list.row({ element: h.div.class('sequence-row'), item: candidate }).children(
                                    list.cell(h.div.class('sequence-cell'), candidate, 0).children(
                                        list.select(h, {
                                            item: candidate,
                                            view: (checkbox) =>
                                                checkbox.root(h.button.class('editor-checkbox', 'sequence-checkbox').attr('data-row', '')).children(checkbox.indicator(h.span.class('checkbox-box').attr('data-center', '')).children(Icon(h, { key: `composition-select-${candidate.id}`, props: { icon: Check } }))),
                                        }),
                                        list.handle({ element: h.button.class('sequence-handle').attr('data-center', ''), item: candidate }).children(Icon(h, { key: `composition-handle-${candidate.id}`, props: { icon: GripVertical } })),
                                        Button(h, { onPress: onSelect(candidate.id) })
                                            .class('sequence-item', 'caption')
                                            .attr('aria-pressed', `${Option.exists(item, ({ id }) => id === candidate.id)}`)
                                            .children(candidate.items.every((placement) => placement.kind === 'image') ? h.div.attr('inert', '').children(CompositionGrid(h, { active: false, composition: candidate, presentation: 'thumbnail', renderMedia: true })) : undefined, Labels.compositionLabel(candidate)),
                                    ),
                                ),
                            ),
                        ),
                        list.status(h.div),
                    );
                },
            }),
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
                            CompositionGrid(h, { active: true, composition: current, presentation: 'preview', renderMedia: true }),
                            h.div.class('field-pair').children(
                                ScaleChoice(h, {
                                    key: `scale-${current.id}`,
                                    props: { label: 'Scale', value: current.scale, options: Labels.literalOptions(Portfolio.Composition.Scale.literals) },
                                    onEmit: { Changed: ({ value }) => replaceItem(current.id, { ...current, scale: value }) },
                                }),
                                AlignmentChoice(h, {
                                    key: `align-${current.id}`,
                                    props: { label: 'Alignment', value: current.align, options: Labels.literalOptions(Portfolio.Composition.Alignment.literals) },
                                    onEmit: { Changed: ({ value }) => replaceItem(current.id, { ...current, align: value }) },
                                }),
                            ),
                            fields('first', first, (next) => (second === undefined ? [next] : [next, second])),
                            second === undefined ? undefined : fields('second', second, (next) => [first, next]),
                            h.div.attr('data-row', '').children(
                                second === undefined
                                    ? Array.match(pairCandidates, {
                                          onEmpty: () => undefined,
                                          onNonEmpty: (pairs) =>
                                              PairMenu(h, {
                                                  key: `pair-${current.id}`,
                                                  props: { label: 'Pair with', items: Array.map(pairs, (pair) => ({ value: pair, label: Labels.placementTitle(pair.items[0]) })) },
                                                  onEmit: { Picked: ({ value }) => onUpdateCompositions(entry.compositions.filter((candidate) => candidate.id !== value.id).map((candidate) => (candidate.id === current.id ? { ...candidate, items: [first, value.items[0]] } : candidate))) },
                                              }),
                                      })
                                    : [
                                          Button(h, { onPress: replaceItem(current.id, { ...current, items: [second, first] }) })
                                              .class('button', 'button-outline')
                                              .children('Swap order'),
                                          Button(h, {
                                              onPress: replaceItem(current.id, { ...current, items: [first] }, { ...current, id: Portfolio.Composition.fields.id.make(SecureRandom.uuidV7Unsafe()), items: [second] }),
                                          })
                                              .class('button', 'button-outline')
                                              .children('Unpair'),
                                      ],
                                Button(h, { onPress: onRemove(compositionRemoval, remaining(new Set([current.id]))) })
                                    .class('button', 'button-ghost')
                                    .children(compositionRemoval.title),
                            ),
                        );
                },
            }),
        ),
    ];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Compositions };
