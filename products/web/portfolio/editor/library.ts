import { RovingFocus } from '@rasm/web-interaction/focus/roving';
import { ActionMenu } from '@rasm/web-ui/actions/menu';
import { Icon } from '@rasm/web-ui/display/icon';
import { Array, Option, Record } from 'effect';
import { Component, Mount, type Renderer } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { FileText, Film } from 'lucide';
import { PlacementFigure } from '#/media/placement-figure';
import { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import { Placement } from '#/model/placement';
import { Portfolio } from '#/model/portfolio';

// --- [VALUES] --------------------------------------------------------------------------

const deleteConfirmation = Labels.confirm('Delete file', 'Deletion is permanent');

// --- [OPERATIONS] ----------------------------------------------------------------------

const summary = Asset.matchOrElse({ pdf: ({ size, pages }) => [Labels.format.bytes(size), Labels.format.count(pages.length, { one: 'sheet', other: 'sheets' })] }, ({ size }) => [Labels.format.bytes(size)]);

const Library = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly assets: typeof Asset.Library.Service;
        readonly portfolio: Portfolio;
        readonly published: Portfolio;
        readonly chosenId: typeof Asset.Id.Type | null;
        readonly filesRef: Renderer.Ref<HTMLDivElement>;
        readonly detailRef: Renderer.Ref<HTMLHeadingElement>;
        readonly onChoose: (id: typeof Asset.Id.Type | null) => Msg;
        readonly onPlace: (entryId: (typeof Portfolio.Entry)['Type']['id'], assetId: typeof Asset.Id.Type) => Msg;
        readonly onUseHero: (placement: typeof Placement.Type) => Msg;
        readonly onDelete: (prompt: ReturnType<typeof Labels.confirm>, id: typeof Asset.Id.Type) => Msg;
    },
) => {
    const { assets, portfolio, published, chosenId, filesRef, detailRef, onChoose, onPlace, onUseHero, onDelete } = options;
    const selected = chosenId === null ? Option.none() : Record.get(assets, chosenId);
    const items = Record.values(assets);
    return h.section
        .class('library')
        .attr('data-stack', '')
        .children(
            h.header.attr('data-row', 'between').children(h.h3.class('heading').children('Library'), h.span.class('meta').children(Labels.format.count(items.length, { one: 'file', other: 'files' }))),
            h.div.class('library-layout').children(
                h.div
                    .ref(filesRef)
                    .class('library-files')
                    .attrs({ role: 'listbox', 'aria-label': 'Source files', tabindex: '-1', 'data-chosen': selected.pipe(Option.as(''), Option.getOrUndefined) })
                    .onMount(
                        RovingFocus({ current: chosenId ?? undefined, typeahead: true }).pipe(
                            Mount.map((event) =>
                                RovingFocus.Event.isAnyOf(['Picked', 'Toggled'])(event)
                                    ? Option.match(
                                          Array.findFirst(items, ({ id }) => id === event.id),
                                          { onNone: () => Component.noop, onSome: ({ id }) => onChoose(id) },
                                      )
                                    : Component.noop,
                            ),
                        ),
                    )
                    .children(
                        items.map((asset) => {
                            const isSelected = chosenId === asset.id;
                            return h.div
                                .key(asset.id)
                                .class('library-file')
                                .attrs({ role: 'option', 'aria-selected': `${isSelected}`, 'data-selected': isSelected ? '' : undefined, [RovingFocus.item]: asset.id })
                                .on('click', onChoose(asset.id))
                                .children(
                                    h.div
                                        .class('library-thumb')
                                        .attrs({ 'data-center': '', 'data-surface': 'panel' })
                                        .children(
                                            Asset.match(asset, {
                                                pdf: () => Icon(h, FileText),
                                                video: () => Icon(h, Film),
                                                image: (image) => PlacementFigure(h, { key: `lib-${image.id}`, props: { active: false, placement: Array.headNonEmpty(Placement.fromAsset(image)), presentation: 'thumbnail' } }),
                                            }),
                                        ),
                                    h.span.class('asset-name', 'caption').children(asset.name),
                                    h.span.class('meta', 'meta-line').children(Labels.joinDetails(summary(asset))),
                                );
                        }),
                    ),
                Option.match(selected, {
                    onNone: () => h.p.class('hint').children('Select file to preview or place'),
                    onSome: (asset) => {
                        const usedIn = Record.keys(Record.filter({ draft: portfolio, 'published work': published }, (document) => Portfolio.assetIds(document).has(asset.id)));
                        const placement = Array.headNonEmpty(Placement.fromAsset(asset));
                        return h.div
                            .class('library-detail')
                            .attr('data-stack', '')
                            .children(
                                Button(h, { onPress: onChoose(null) })
                                    .class('button', 'button-ghost')
                                    .children('Back to files'),
                                h.h4.ref(detailRef).attr('tabindex', '-1').children(asset.name),
                                h.div
                                    .class('library-preview')
                                    .attrs({ 'data-center': '', 'data-surface': 'panel' })
                                    .children(PlacementFigure(h, { key: `detail-${asset.id}`, props: { active: true, placement, presentation: 'expandable' } })),
                                h.div.attr('data-row', '').children(
                                    Array.isReadonlyArrayNonEmpty(portfolio.entries) &&
                                        ActionMenu(h, { key: `add-entry-${asset.id}`, label: 'Add to entry', trigger: h.button.class('button', 'button-outline').children('Add to entry'), actions: portfolio.entries.map((entry) => ({ id: entry.id, label: Portfolio.Entry.label(entry), message: onPlace(entry.id, asset.id) })) }),
                                    Button(h, { onPress: onUseHero(placement) })
                                        .class('button', 'button-ghost')
                                        .children('Use as hero'),
                                ),
                                h.p.class('hint').children(Labels.joinDetails([...summary(asset), usedIn.length > 0 ? `Used in ${Labels.format.list(usedIn)}` : undefined])),
                                h.details.class('hint').children(
                                    h.summary('Deletion'),
                                    usedIn.length > 0 ? h.p('Remove its placements and publish before deleting') : undefined,
                                    Button(h, { props: { disabled: usedIn.length > 0 }, onPress: onDelete(deleteConfirmation, asset.id) })
                                        .class('button', 'button-ghost')
                                        .children(deleteConfirmation.title),
                                ),
                            );
                    },
                }),
            ),
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Library };
