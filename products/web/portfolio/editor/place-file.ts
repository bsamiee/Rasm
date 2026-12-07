import { Lucide } from '@rasm/web-ui/icons/lucide';
import { ActionMenu } from '@rasm/web-ui/interaction/action-menu';
import { Array, Function, Option, Record, Result, Schema, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Checkbox, CheckboxGroup } from 'effect/ui/kit';
import { Check } from 'lucide';
import { Labels } from '#/media/labels';
import { MediaFigure } from '#/media/media-figure';
import { AssetId, Assets } from '#/model/asset';
import { Composition, Placement } from '#/model/placement';

// --- [MODELS] --------------------------------------------------------------------------

const PlaceFileProps = Schema.Struct({
    assets: Schema.toType(Assets.schema),
    assetId: Schema.NullOr(AssetId),
});

const PlaceFileModel = Schema.Struct({
    order: Schema.Array(Schema.String),
});

const PlaceFileMessage = UiSchema.TaggedEnum({
    SelectedAsset: { assetId: AssetId },
    UpdatedOrder: { order: Schema.Array(Schema.String) },
    ResetOrder: {},
    ClickedAdd: {},
});

const PlaceFileEvents = UiSchema.TaggedEnum({
    SelectedAsset: { assetId: Schema.NullOr(AssetId) },
    AddedCompositions: { compositions: Composition.pipe(Schema.toType, Schema.Array) },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const PlaceFile = Html.component({
    name: 'PlaceFile',
    props: PlaceFileProps,
    model: PlaceFileModel,
    message: PlaceFileMessage,
    events: PlaceFileEvents,
}).make({
    init: () => ({ order: [] }),
    onPropsChange: (props, prev) => (props.assetId === prev.assetId ? undefined : PlaceFileMessage.ResetOrder()),
    update: {
        SelectedAsset: ($, { assetId }) => $.evolve({ order: [] }).emit(PlaceFileEvents.SelectedAsset({ assetId })),
        UpdatedOrder: ($, { order }) => $.evolve({ order }),
        ResetOrder: ($) => $.evolve({ order: [] }),
        ClickedAdd: ($) => {
            const file = $.props.assetId === null ? Option.none() : Record.get($.props.assets, $.props.assetId);
            const placements = Option.toArray(file).flatMap(Placement.fromAsset);
            const pages = placements.filter((placement) => placement.kind === 'pdf');
            const chosen = pages.length > 0 ? Array.filterMap($.model.order, (number) => Result.fromOption(Array.get(pages, Number(number) - 1), Function.constVoid)) : placements;
            const compositions = chosen.map((placement) => Composition.make({ id: Composition.fields.id.make(SecureRandom.uuidV7Unsafe()), items: [placement] }));
            return $.evolve({ order: [] }).emit(PlaceFileEvents.AddedCompositions({ compositions }));
        },
    },
    view: (h, model) => {
        const { assets, assetId } = h.props;
        const file = assetId === null ? Option.none() : Record.get(assets, assetId);
        const placements = Option.toArray(file).flatMap(Placement.fromAsset);
        const pages = placements.filter((placement) => placement.kind === 'pdf');
        const chosen = pages.length > 0 ? Array.filterMap(model.order, (number) => Result.fromOption(Array.get(pages, Number(number) - 1), Function.constVoid)) : placements;
        const allValues = pages.map(({ page }) => `${page.number}`);
        return h.div.class('place-file').children(
            pages.length > 0 ? h.p.class('hint').children('Select sheets in presentation order. Publishing any sheet makes whole PDF public') : undefined,
            ActionMenu(h, {
                key: 'source-file',
                props: {
                    label: Option.match(file, { onNone: () => 'Select file', onSome: Struct.get('name') }),
                    ariaLabel: 'Source file',
                    items: Record.values(assets).map((asset) => ({ value: asset.id, label: asset.name })),
                    triggerClass: 'menu-trigger',
                    positionerClass: 'popup-positioner',
                    popupClass: 'popup-surface',
                    itemClass: 'popup-item',
                },
                onEmit: {
                    Picked: ({ value }) => {
                        const found = Record.values(assets).find((asset) => asset.id === value);
                        return found === undefined ? undefined : PlaceFileMessage.SelectedAsset({ assetId: found.id });
                    },
                },
            }),
            h.div.class('place-summary').children(
                h.p.class('hint').children(Labels.joinDetails([Labels.format.count(chosen.length, { other: 'selected' }), pages.length > 0 ? Labels.format.count(pages.length, { one: 'sheet', other: 'sheets' }) : undefined])),
                Button(h, { props: { disabled: chosen.length === 0 }, onPress: PlaceFileMessage.ClickedAdd() })
                    .class('button', 'button-outline')
                    .children(`Add ${Labels.format.count(chosen.length, { one: 'composition', other: 'compositions' })}`),
            ),
            pages.length > 0
                ? CheckboxGroup(h, {
                      key: 'sheet-order',
                      props: { value: model.order, allValues },
                      onEmit: { Updated: ({ value }) => PlaceFileMessage.UpdatedOrder({ order: value }) },
                      view: (group) =>
                          group.root(h.div.class('sheet-grid').attr('aria-label', 'Sheets in presentation order')).children(
                              h.div.class('actions').children(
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
                                  return h.div.key(number).children(
                                      MediaFigure(h, {
                                          key: `sheet-${placement.asset.id}-${placement.page.number}`,
                                          props: { active: true, placement, presentation: 'thumbnail', priority: false, renderMedia: true },
                                      }),
                                      Checkbox(h, {
                                          key: `check-${number}`,
                                          props: { value: number },
                                          view: (checkbox) =>
                                              checkbox
                                                  .root(h.button.class('editor-checkbox'))
                                                  .children(
                                                      checkbox.indicator(h.span.class('checkbox-box')).children(Lucide(h, Check, { size: 14, className: 'lucide-check' })),
                                                      h.span.class('sheet-choice-label').children(Labels.sheetLabel(placement.page, pages.length), position === -1 ? undefined : h.span(`Order ${position + 1}`)),
                                                  ),
                                      }),
                                  );
                              }),
                          ),
                  })
                : chosen.map((placement) =>
                      h.div
                          .key(placement.asset.id)
                          .class('place-preview')
                          .children(
                              MediaFigure(h, {
                                  key: `preview-${placement.asset.id}`,
                                  props: { active: true, placement, presentation: 'expandable', priority: false, renderMedia: true },
                              }),
                          ),
                  ),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PlaceFile };
