import { Icon } from '@rasm/web-ui/display/icon';
import { InputSelect } from '@rasm/web-ui/input/select';
import type { Localized } from '@rasm/web-ui/localized';
import { Array, Option, Record } from 'effect';
import { Button, Checkbox, CheckboxGroup } from 'effect/ui/kit';
import { Check } from 'lucide';
import { EditorMessage } from '#/editor/message';
import type { EditorState } from '#/editor/state';
import { PlacementFigure } from '#/media/placement-figure';
import { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import { Placement } from '#/model/placement';

// --- [COMPOSITION] ---------------------------------------------------------------------

const LibraryPicker = (h: Localized<typeof EditorMessage.Type>, assets: typeof Asset.Library.Service, picker: typeof EditorState.EntriesPage.cases.Picker.Type) => {
    const { entryId, assetId, order } = picker;
    const select = (selected: readonly string[]) => EditorMessage.ChangedPicker({ picker: { ...picker, order: selected } });
    const available = Option.fromNullOr(assetId)
        .pipe(
            Option.flatMap((id) => Record.get(assets, id)),
            Option.toArray,
        )
        .flatMap(Placement.fromAsset);
    const pages = available.filter((placement) => placement.kind === 'pdf');
    const placements = Array.isReadonlyArrayNonEmpty(pages) ? Array.getSomes(order.map((number) => Array.get(pages, Number(number) - 1))) : available;
    const positions = new Map(order.map((number, index) => [number, index + 1]));
    const allValues = pages.map(({ page }) => `${page.number}`);
    const files = Record.values(assets);
    return h.div
        .key(`picker-${entryId}-${assetId ?? 'none'}`)
        .attr('data-stack', '')
        .children(
            pages.length > 0 ? h.p.class('hint').children('Select sheets in presentation order. Publishing any sheet makes whole PDF public') : undefined,
            Array.isReadonlyArrayNonEmpty(files) && InputSelect(h, { key: 'source-file', label: 'Source file', value: assetId, options: files.map(({ id, name }) => ({ value: id, label: name })), onCommit: (id) => EditorMessage.ChangedPicker({ picker: { ...picker, assetId: id, order: [] } }) }),
            h.div.attr('data-row', 'between').children(
                h.p.class('hint').children(Labels.joinDetails([Labels.format.count(placements.length, { other: 'selected' }), pages.length > 0 ? Labels.format.count(pages.length, { one: 'sheet', other: 'sheets' }) : undefined])),
                Button(h, { props: { disabled: placements.length === 0 }, onPress: EditorMessage.RequestedCompositions({ picker, placements }) })
                    .class('button', 'button-outline')
                    .children(`Add ${Labels.format.count(placements.length, { one: 'composition', other: 'compositions' })}`),
            ),
            pages.length > 0
                ? CheckboxGroup(h, {
                      key: 'sheet-order',
                      props: { value: order, allValues },
                      onEmit: { Updated: ({ value }) => select(value) },
                      view: (group) =>
                          group.root(h.div.class('sheet-grid').attr('aria-label', 'Sheets in presentation order')).children(
                              h.div.attr('data-row', '').children(
                                  Button(h, { onPress: select(allValues) })
                                      .class('button', 'button-ghost')
                                      .children('All sheets'),
                                  Button(h, { onPress: select([]) })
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
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { LibraryPicker };
