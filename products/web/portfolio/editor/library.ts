import { ActionMenu } from '@rasm/web-ui/collection/action-menu';
import { Icon } from '@rasm/web-ui/display/icon';
import type { Overlay } from '@rasm/web-ui/overlay/host';
import { Array, ByteSize, Option, Record, Schema } from 'effect';
import type { Command, Renderer } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { FileText, Film } from 'lucide';
import { MediaFigure } from '#/media/figure';
import { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import { Placement } from '#/model/placement';
import { Portfolio } from '#/model/portfolio';

// --- [CONSTANTS] -----------------------------------------------------------------------

const deletion = Labels.confirm('Delete file', 'Deletion is permanent');

// --- [OPERATIONS] ----------------------------------------------------------------------

const summary = Asset.matchOrElse({ pdf: ({ size, pages }) => [Labels.format.bytes(ByteSize.bytes(size)), Labels.format.count(pages.length, { one: 'sheet', other: 'sheets' })] }, ({ size }) => [Labels.format.bytes(ByteSize.bytes(size))]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const EntryMenu = ActionMenu.of(Schema.toType(Portfolio.Entry));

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
        readonly onDelete: (prompt: Command.ArgsOf<typeof Overlay.Confirm.args>, id: typeof Asset.Id.Type) => Msg;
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
                    .attrs({
                        role: 'grid',
                        'aria-label': 'Source files',
                        tabindex: '-1',
                        'data-chosen': selected.pipe(Option.as(''), Option.getOrUndefined),
                    })
                    .children(
                        items.map((asset) => {
                            const isSelected = chosenId === asset.id;
                            return h.div
                                .key(asset.id)
                                .class('library-file')
                                .attrs({
                                    role: 'row',
                                    'aria-label': asset.name,
                                    'aria-selected': `${isSelected}`,
                                    'data-selected': isSelected ? '' : undefined,
                                })
                                .children(
                                    h.div.attr('role', 'gridcell').children(
                                        Button(h, { onPress: onChoose(asset.id) })
                                            .class('library-file-button')
                                            .children(
                                                h.div
                                                    .class('library-thumb')
                                                    .attrs({ 'data-center': '', 'data-surface': 'panel' })
                                                    .children(
                                                        Asset.match(asset, {
                                                            pdf: () => Icon(h, { key: `library-${asset.id}`, props: { icon: FileText } }),
                                                            video: () => Icon(h, { key: `library-${asset.id}`, props: { icon: Film } }),
                                                            image: (image) =>
                                                                MediaFigure(h, {
                                                                    key: `lib-${image.id}`,
                                                                    props: { active: false, placement: Array.headNonEmpty(Placement.fromAsset(image)), presentation: 'thumbnail', priority: false, renderMedia: true },
                                                                }),
                                                        }),
                                                    ),
                                                h.span.class('asset-name', 'caption').children(asset.name),
                                                h.span.class('meta', 'meta-line').children(Labels.joinDetails(summary(asset))),
                                            ),
                                    ),
                                );
                        }),
                    ),
                Option.match(selected, {
                    onNone: () => h.p.class('hint').children('Select file to preview or place'),
                    onSome: (asset) => {
                        const uses = Record.keys(Record.filter({ draft: portfolio, 'published work': published }, (document) => Portfolio.assetIds(document).has(asset.id)));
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
                                    .children(
                                        MediaFigure(h, {
                                            key: `detail-${asset.id}`,
                                            props: { active: true, placement, presentation: 'expandable', priority: false, renderMedia: true },
                                        }),
                                    ),
                                h.div.attr('data-row', '').children(
                                    Array.isReadonlyArrayNonEmpty(portfolio.entries) &&
                                        EntryMenu(h, {
                                            key: `add-entry-${asset.id}`,
                                            props: { label: 'Add to entry', items: Array.map(portfolio.entries, (entry) => ({ value: entry, label: Labels.entryTitle(entry) })) },
                                            onEmit: { Picked: ({ value }) => onPlace(value.id, asset.id) },
                                        }),
                                    Button(h, { onPress: onUseHero(placement) })
                                        .class('button', 'button-ghost')
                                        .children('Use as hero'),
                                ),
                                h.p.class('hint').children(Labels.joinDetails([...summary(asset), uses.length > 0 ? `Used in ${Labels.format.list(uses)}` : undefined])),
                                h.details.class('hint').children(
                                    h.summary('Deletion'),
                                    uses.length > 0 ? h.p('Remove its placements and publish before deleting') : undefined,
                                    Button(h, { props: { disabled: uses.length > 0 }, onPress: onDelete(deletion, asset.id) })
                                        .class('button', 'button-ghost')
                                        .children(deletion.title),
                                ),
                            );
                    },
                }),
            ),
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Library };
