import { Lucide } from '@rasm/web-ui/icons/lucide';
import { ActionMenu } from '@rasm/web-ui/interaction/action-menu';
import { ConfirmDialog } from '@rasm/web-ui/interaction/confirm-dialog';
import { Array, ByteSize, Option, Record } from 'effect';
import type { Renderer } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { FileText, Film } from 'lucide';
import { Labels } from '#/media/labels';
import { MediaFigure } from '#/media/media-figure';
import { Asset, type Assets } from '#/model/asset';
import { Placement } from '#/model/placement';
import { type Entry, Portfolio } from '#/model/portfolio';

// --- [OPERATIONS] ----------------------------------------------------------------------

const summary = Asset.matchOrElse({ pdf: ({ size, pages }) => [Labels.format.bytes(ByteSize.bytes(size)), Labels.format.count(pages.length, { one: 'sheet', other: 'sheets' })] }, ({ size }) => [Labels.format.bytes(ByteSize.bytes(size))]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Library = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly assets: Assets['Service'];
        readonly portfolio: Portfolio;
        readonly published: Portfolio;
        readonly chosenId: keyof Assets['Service'] | null;
        readonly filesRef: Renderer.Ref<HTMLDivElement>;
        readonly detailRef: Renderer.Ref<HTMLHeadingElement>;
        readonly onChoose: (id: keyof Assets['Service'] | null) => Msg;
        readonly onPlace: (entryId: Entry['id'], assetId: keyof Assets['Service']) => Msg;
        readonly onUseHero: (placement: typeof Placement.Type) => Msg;
        readonly onDelete: (id: keyof Assets['Service']) => Msg;
    },
) => {
    const { assets, portfolio, published, chosenId, filesRef, detailRef, onChoose, onPlace, onUseHero, onDelete } = options;
    const selected = chosenId === null ? Option.none() : Record.get(assets, chosenId);
    const items = Record.values(assets);
    return h.section.class('library').children(
        h.header(h.h3('Library'), h.span(Labels.format.count(items.length, { one: 'file', other: 'files' }))),
        h.div.class('library-layout').children(
            h.div
                .ref(filesRef)
                .class('library-files')
                .attrs({
                    role: 'grid',
                    'aria-label': 'Source files',
                    tabindex: '-1',
                    'data-chosen': Option.isSome(selected) ? '' : undefined,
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
                                            h.div.class('library-thumb').children(
                                                Asset.match(asset, {
                                                    pdf: () => Lucide(h, FileText, { size: 24 }),
                                                    video: () => Lucide(h, Film, { size: 24 }),
                                                    image: (image) =>
                                                        MediaFigure(h, {
                                                            key: `lib-${image.id}`,
                                                            props: { active: false, placement: Array.headNonEmpty(Placement.fromAsset(image)), presentation: 'thumbnail', priority: false, renderMedia: true },
                                                        }),
                                                }),
                                            ),
                                            h.span.class('asset-name').children(asset.name),
                                            h.span.class('meta-line').children(Labels.joinDetails(summary(asset))),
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
                    return h.div.class('library-detail').children(
                        Button(h, { onPress: onChoose(null) })
                            .class('button', 'button-ghost')
                            .children('Back to files'),
                        h.h4.ref(detailRef).attr('tabindex', '-1').children(asset.name),
                        h.div.class('library-preview').children(
                            MediaFigure(h, {
                                key: `detail-${asset.id}`,
                                props: { active: true, placement, presentation: 'expandable', priority: false, renderMedia: true },
                            }),
                        ),
                        h.div.class('actions').children(
                            portfolio.entries.length > 0
                                ? ActionMenu(h, {
                                      key: `add-entry-${asset.id}`,
                                      props: {
                                          label: 'Add to entry',
                                          items: portfolio.entries.map((entry) => ({ value: entry.id, label: Labels.entryTitle(entry) })),
                                          triggerClass: 'menu-trigger',
                                          positionerClass: 'popup-positioner',
                                          popupClass: 'popup-surface',
                                          itemClass: 'popup-item',
                                      },
                                      onEmit: {
                                          Picked: ({ value }) => {
                                              const entry = portfolio.entries.find((candidate) => candidate.id === value);
                                              return entry === undefined ? undefined : onPlace(entry.id, asset.id);
                                          },
                                      },
                                  })
                                : undefined,
                            Button(h, { onPress: onUseHero(placement) })
                                .class('button', 'button-ghost')
                                .children('Use as hero'),
                        ),
                        h.p.class('hint').children(Labels.joinDetails([...summary(asset), uses.length > 0 ? `Used in ${Labels.format.list(uses)}` : undefined])),
                        h.details.class('hint').children(
                            h.summary('Deletion'),
                            uses.length > 0 ? h.p('Remove its placements and publish before deleting') : undefined,
                            ConfirmDialog(h, {
                                key: `delete-${asset.id}`,
                                props: {
                                    ...Labels.confirmation,
                                    description: 'Deletion is permanent',
                                    triggerLabel: 'Delete file',
                                    title: 'Delete file',
                                    confirmLabel: 'Delete file',
                                    disabled: uses.length > 0,
                                },
                                onEmit: { Confirmed: () => onDelete(asset.id) },
                            }),
                        ),
                    );
                },
            }),
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Library };
