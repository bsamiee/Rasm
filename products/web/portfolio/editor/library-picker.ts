import { Icon } from '@rasm/web-ui/display/icon';
import { InputSelect } from '@rasm/web-ui/input/select';
import { Localized } from '@rasm/web-ui/localized';
import { Array, Option, Record, Schema } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Checkbox, CheckboxGroup } from 'effect/ui/kit';
import { Check } from 'lucide';
import { EditorState } from '#/editor/state';
import { PlacementFigure } from '#/media/placement-figure';
import { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import { Placement } from '#/model/placement';
import { Portfolio } from '#/model/portfolio';

// --- [TYPES] ---------------------------------------------------------------------------

const LibraryPickerProps = Schema.Struct({ assets: Schema.toType(Asset.Library.schema), assetId: Schema.NullOr(Asset.Id) });

const LibraryPickerModel = Schema.Struct({ order: Schema.Array(Schema.String) });

const LibraryPickerMessage = UiSchema.TaggedEnum({ SelectedAsset: { assetId: Asset.Id }, UpdatedOrder: LibraryPickerModel.fields, ClickedAdd: {}, MadeIds: { ids: Schema.Array(Schema.String) } });

const LibraryPickerEvents = UiSchema.TaggedEnum({ SelectedAsset: { assetId: Schema.NullOr(Asset.Id) }, AddedCompositions: { compositions: Portfolio.Composition.pipe(Schema.toType, Schema.Array) } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const readPlacements = ({ assets, assetId }: typeof LibraryPickerProps.Type, order: readonly string[]) => {
    const file = Option.fromNullOr(assetId).pipe(Option.flatMap((id) => Record.get(assets, id)));
    const placements = Option.toArray(file).flatMap(Placement.fromAsset);
    const pages = placements.filter((placement) => placement.kind === 'pdf');
    return { pages, placements: Array.isReadonlyArrayNonEmpty(pages) ? Array.getSomes(Array.map(order, (number) => Array.get(pages, Number(number) - 1))) : placements };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const LibraryPicker = Html.component({ name: 'LibraryPicker', props: LibraryPickerProps, model: LibraryPickerModel, message: LibraryPickerMessage, events: LibraryPickerEvents, reads: Localized.reads }).make({
    init: () => ({ order: [] }),
    update: {
        SelectedAsset: ($, { assetId }) => $.evolve({ order: [] }).emit(LibraryPickerEvents.SelectedAsset({ assetId })),
        UpdatedOrder: ($, { order }) => $.evolve({ order }),
        ClickedAdd: ($) => $.run(Command.map(EditorState.MakeIds.make({ count: readPlacements($.props, $.model.order).placements.length }), (ids) => LibraryPickerMessage.MadeIds({ ids }))),
        MadeIds: ($, { ids }) => $.evolve({ order: [] }).emit(LibraryPickerEvents.AddedCompositions({ compositions: Array.zipWith(ids, readPlacements($.props, $.model.order).placements, (id, placement) => Portfolio.Composition.make({ id: Portfolio.Composition.fields.id.make(id), items: [placement] })) })),
    },
    view: (h, model) => {
        const { assets } = h.props;
        const { pages, placements } = readPlacements(h.props, model.order);
        const positions = new Map(model.order.map((number, index) => [number, index + 1]));
        const allValues = pages.map(({ page }) => `${page.number}`);
        const files = Record.values(assets);
        return h.div.attr('data-stack', '').children(
            pages.length > 0 ? h.p.class('hint').children('Select sheets in presentation order. Publishing any sheet makes whole PDF public') : undefined,
            Array.isReadonlyArrayNonEmpty(files) && InputSelect(h, { key: 'source-file', label: 'Source file', value: h.props.assetId, options: files.map(({ id, name }) => ({ value: id, label: name })), onCommit: (assetId) => LibraryPickerMessage.SelectedAsset({ assetId }) }),
            h.div.attr('data-row', 'between').children(
                h.p.class('hint').children(Labels.joinDetails([Labels.format.count(placements.length, { other: 'selected' }), pages.length > 0 ? Labels.format.count(pages.length, { one: 'sheet', other: 'sheets' }) : undefined])),
                Button(h, { props: { disabled: placements.length === 0 }, onPress: LibraryPickerMessage.ClickedAdd() })
                    .class('button', 'button-outline')
                    .children(`Add ${Labels.format.count(placements.length, { one: 'composition', other: 'compositions' })}`),
            ),
            pages.length > 0
                ? CheckboxGroup(h, {
                      key: 'sheet-order',
                      props: { value: model.order, allValues },
                      onEmit: { Updated: ({ value }) => LibraryPickerMessage.UpdatedOrder({ order: value }) },
                      view: (group) =>
                          group.root(h.div.class('sheet-grid').attr('aria-label', 'Sheets in presentation order')).children(
                              h.div.attr('data-row', '').children(
                                  Button(h, { onPress: LibraryPickerMessage.UpdatedOrder({ order: allValues }) })
                                      .class('button', 'button-ghost')
                                      .children('All sheets'),
                                  Button(h, { onPress: LibraryPickerMessage.UpdatedOrder({ order: [] }) })
                                      .class('button', 'button-ghost')
                                      .children('Clear'),
                              ),
                              pages.map((placement) => {
                                  const number = `${placement.page.number}`;
                                  const position = positions.get(number);
                                  return h.div
                                      .key(number)
                                      .children(
                                          PlacementFigure(h, { key: `sheet-${placement.asset.id}-${placement.page.number}`, props: { active: true, placement, presentation: 'thumbnail' } }),
                                          Checkbox(h, {
                                              key: `check-${number}`,
                                              props: { value: number },
                                              view: (checkbox) =>
                                                  checkbox
                                                      .root(h.button.class('editor-checkbox').attr('data-row', ''))
                                                      .children(
                                                          checkbox.indicator(h.span.class('checkbox-box').attr('data-center', '')).children(Icon(h, Check)),
                                                          h.span.class('caption').children(Asset.sheetLabel(placement.page, placement.asset), position === undefined ? undefined : h.span.class('meta', 'meta-line').children(`Order ${position}`)),
                                                      ),
                                          }),
                                      );
                              }),
                          ),
                  })
                : placements.map((placement) =>
                      h.div
                          .key(placement.asset.id)
                          .class('picker-preview')
                          .children(PlacementFigure(h, { key: `preview-${placement.asset.id}`, props: { active: true, placement, presentation: 'expandable' } })),
                  ),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { LibraryPicker };
