import { ActionMenu } from '@rasm/web-ui/collection/action-menu';
import { Icon } from '@rasm/web-ui/display/icon';
import { Array, Option, Record, Schema, Struct } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Checkbox, CheckboxGroup } from 'effect/ui/kit';
import { Check } from 'lucide';
import { EditorState } from '#/editor/state';
import { MediaFigure } from '#/media/figure';
import { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import { Placement } from '#/model/placement';
import { PortfolioComposition } from '#/model/portfolio';

// --- [TYPES] ---------------------------------------------------------------------------

const PlaceFileProps = Schema.Struct({ assets: Schema.toType(Asset.Library.schema), assetId: Schema.NullOr(Asset.Id) });

const PlaceFileModel = Schema.Struct({ order: Schema.Array(Schema.String) });

const PlaceFileMessage = UiSchema.TaggedEnum({ SelectedAsset: { assetId: Asset.Id }, UpdatedOrder: { order: Schema.Array(Schema.String) }, ClickedAdd: {}, MadeIds: { ids: Schema.Array(Schema.String) } });

const PlaceFileEvents = UiSchema.TaggedEnum({ SelectedAsset: { assetId: Schema.NullOr(Asset.Id) }, AddedCompositions: { compositions: PortfolioComposition.pipe(Schema.toType, Schema.Array) } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const readPlacements = ({ assets, assetId }: typeof PlaceFileProps.Type, order: readonly string[]) => {
    const file = Option.fromNullOr(assetId).pipe(Option.flatMap((id) => Record.get(assets, id)));
    const placements = Option.toArray(file).flatMap(Placement.fromAsset);
    const pages = placements.filter((placement) => placement.kind === 'pdf');
    return { file, pages, placements: Array.isReadonlyArrayNonEmpty(pages) ? Array.getSomes(Array.map(order, (number) => Array.get(pages, Number(number) - 1))) : placements };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const AssetMenu = ActionMenu.of(Asset);

const PlaceFile = Html.component({ name: 'PlaceFile', props: PlaceFileProps, model: PlaceFileModel, message: PlaceFileMessage, events: PlaceFileEvents }).make({
    init: () => ({ order: [] }),
    update: {
        SelectedAsset: ($, { assetId }) => $.evolve({ order: [] }).emit(PlaceFileEvents.SelectedAsset({ assetId })),
        UpdatedOrder: ($, { order }) => $.evolve({ order }),
        ClickedAdd: ($) => $.run(Command.map(EditorState.MakeIds.make({ count: readPlacements($.props, $.model.order).placements.length }), (ids) => PlaceFileMessage.MadeIds({ ids }))),
        MadeIds: ($, { ids }) => $.evolve({ order: [] }).emit(PlaceFileEvents.AddedCompositions({ compositions: Array.zipWith(ids, readPlacements($.props, $.model.order).placements, (id, placement) => PortfolioComposition.make({ id: PortfolioComposition.fields.id.make(id), items: [placement] })) })),
    },
    view: (h, model) => {
        const { assets } = h.props;
        const { file, pages, placements } = readPlacements(h.props, model.order);
        const allValues = pages.map(({ page }) => `${page.number}`);
        const files = Record.values(assets);
        return h.div.attr('data-stack', '').children(
            pages.length > 0 ? h.p.class('hint').children('Select sheets in presentation order. Publishing any sheet makes whole PDF public') : undefined,
            Array.isReadonlyArrayNonEmpty(files) &&
                AssetMenu(h, {
                    key: 'source-file',
                    props: { label: Option.match(file, { onNone: () => 'Select', onSome: Struct.get('name') }), ariaLabel: 'Source file', items: Array.map(files, (asset) => ({ value: asset, label: asset.name })) },
                    onEmit: { Picked: ({ value }) => PlaceFileMessage.SelectedAsset({ assetId: value.id }) },
                }),
            h.div.attr('data-row', 'between').children(
                h.p.class('hint').children(Labels.joinDetails([Labels.format.count(placements.length, { other: 'selected' }), pages.length > 0 ? Labels.format.count(pages.length, { one: 'sheet', other: 'sheets' }) : undefined])),
                Button(h, { props: { disabled: placements.length === 0 }, onPress: PlaceFileMessage.ClickedAdd() })
                    .class('button', 'button-outline')
                    .children(`Add ${Labels.format.count(placements.length, { one: 'composition', other: 'compositions' })}`),
            ),
            pages.length > 0
                ? CheckboxGroup(h, {
                      key: 'sheet-order',
                      props: { value: model.order, allValues },
                      onEmit: { Updated: ({ value }) => PlaceFileMessage.UpdatedOrder({ order: value }) },
                      view: (group) =>
                          group.root(h.div.class('sheet-grid').attr('aria-label', 'Sheets in presentation order')).children(
                              h.div.attr('data-row', '').children(
                                  Button(h, { onPress: PlaceFileMessage.UpdatedOrder({ order: allValues }) })
                                      .class('button', 'button-ghost')
                                      .children('All sheets'),
                                  Button(h, { onPress: PlaceFileMessage.UpdatedOrder({ order: [] }) })
                                      .class('button', 'button-ghost')
                                      .children('Clear'),
                              ),
                              pages.map((placement) => {
                                  const number = `${placement.page.number}`;
                                  const position = model.order.indexOf(number);
                                  return h.div
                                      .key(number)
                                      .children(
                                          MediaFigure(h, { key: `sheet-${placement.asset.id}-${placement.page.number}`, props: { active: true, placement, presentation: 'thumbnail', priority: false, renderMedia: true } }),
                                          Checkbox(h, {
                                              key: `check-${number}`,
                                              props: { value: number },
                                              view: (checkbox) =>
                                                  checkbox
                                                      .root(h.button.class('editor-checkbox').attr('data-row', ''))
                                                      .children(
                                                          checkbox.indicator(h.span.class('checkbox-box').attr('data-center', '')).children(Icon(h, { key: `page-${number}`, props: { icon: Check } })),
                                                          h.span.class('caption').children(Labels.sheetLabel(placement.page, pages.length), position === -1 ? undefined : h.span.class('meta', 'meta-line').children(`Order ${position + 1}`)),
                                                      ),
                                          }),
                                      );
                              }),
                          ),
                  })
                : placements.map((placement) =>
                      h.div
                          .key(placement.asset.id)
                          .class('place-preview')
                          .children(MediaFigure(h, { key: `preview-${placement.asset.id}`, props: { active: true, placement, presentation: 'expandable', priority: false, renderMedia: true } })),
                  ),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PlaceFile };
