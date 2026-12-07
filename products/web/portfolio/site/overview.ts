import { Lucide } from '@rasm/web-ui/icons/lucide';
import { Option, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { Dialog, ListNavigation, VirtualGrid } from 'effect/ui/kit';
import { X } from 'lucide';
import { CompositionGrid } from '#/media/composition-grid';
import { Labels } from '#/media/labels';
import { Composition } from '#/model/placement';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAX_COLUMNS = 4;
const COLUMN_WIDTH = 224;
const ROW_HEIGHT = 240;

// --- [MODELS] --------------------------------------------------------------------------

const TileRef = Html.ref('OverviewTile', 'div');

const OverviewProps = Schema.Struct({
    open: Schema.Boolean,
    popupId: Schema.String,
    title: Schema.String,
    compositions: Composition.pipe(Schema.toType, Schema.Array),
    selected: Schema.Int,
});

const OverviewModel = Schema.Struct({
    focused: Schema.Int,
});

const OverviewMessage = UiSchema.TaggedEnum({
    RequestedClose: {},
    MovedFocus: { index: Schema.Int },
    PickedSlide: { slide: Schema.Int },
    SyncedOpen: { selected: Schema.Int },
    CompletedFocus: {},
});

const OverviewEvents = UiSchema.TaggedEnum({
    RequestedClose: {},
    Selected: { slide: Schema.Int },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const nextGridIndex = (key: string, current: number, total: number, cols: number): number | undefined => {
    if (total <= 0) {
        return undefined;
    }
    const last = total - 1;
    switch (key) {
        case 'ArrowRight':
        case 'ArrowLeft':
        case 'Home':
        case 'End': {
            return ListNavigation.target(key, { at: current, last, orientation: 'horizontal', loop: 'none' });
        }
        case 'ArrowDown': {
            return Math.min(last, current + cols);
        }
        case 'ArrowUp': {
            return Math.max(0, current - cols);
        }
        default: {
            return undefined;
        }
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Overview = Html.component({
    name: 'Overview',
    props: OverviewProps,
    model: OverviewModel,
    message: OverviewMessage,
    events: OverviewEvents,
}).make({
    init: ($) => ({ focused: $.props.selected }),
    onPropsChange: (props, prev) => (props.open && !prev.open ? OverviewMessage.SyncedOpen({ selected: props.selected }) : undefined),
    update: {
        RequestedClose: ($) => $.set($.model).emit(OverviewEvents.RequestedClose()),
        MovedFocus: ($, { index }) => $.set({ focused: index }).run(HtmlCommand.focus(TileRef.at(`${index}`), () => OverviewMessage.CompletedFocus())),
        PickedSlide: ($, { slide }) => $.set({ focused: slide }).emit(OverviewEvents.Selected({ slide })),
        SyncedOpen: ($, { selected }) => $.set({ focused: selected }),
        CompletedFocus: ($) => $.model,
    },
    view: (h, model) => {
        const { props } = h;
        const count = props.compositions.length;
        const cols = Math.min(MAX_COLUMNS, Math.max(1, count));
        const rows = Math.ceil(count / cols);
        return h.div.class('overview-host').children(
            Dialog(h, {
                key: 'overview-dialog',
                props: { open: props.open, id: props.popupId },
                onEmit: {
                    RequestedOpen: () => undefined,
                    RequestedClose: () => OverviewMessage.RequestedClose(),
                    Settled: () => undefined,
                },
                view: (dialog) =>
                    h.div.children(
                        dialog.portal(h.div)?.children(
                            dialog.backdrop(h.div.class('modal-backdrop', 'overview-backdrop')),
                            dialog.viewport(h.div.class('modal-viewport')).children(
                                dialog.popup(h.div.class('overview')).children(
                                    h.header(h.div(dialog.title(h.h2.class('eyebrow')).children('Contact sheet'), h.p(props.title)), dialog.close(h.button.class('icon-button').attr('aria-label', 'Close overview')).children(Lucide(h, X, { size: 20, strokeWidth: 1.5 }))),
                                    VirtualGrid(h, {
                                        key: 'overview-grid',
                                        props: {
                                            rows: { count: rows, size: ROW_HEIGHT, overscan: 3, initialCount: Math.min(rows, 4) },
                                            columns: { count: cols, size: COLUMN_WIDTH, initialCount: cols },
                                        },
                                        view: (grid) =>
                                            grid.viewport(h.div.class('overview-grid-viewport').attrs({ role: 'grid', 'aria-label': `Compositions in ${props.title}` })).children(
                                                grid.grid(h.div.attr('role', 'presentation')).children(
                                                    grid.body(h.div.attr('role', 'rowgroup')).children(
                                                        grid.rows.map((rowIndex) =>
                                                            grid.row({ element: h.div.class('overview-row').attr('role', 'presentation').key(`${rowIndex}`), index: rowIndex }).children(
                                                                grid.columns.map((colIndex) => {
                                                                    const slide = rowIndex * cols + colIndex;
                                                                    const composition = props.compositions[slide];
                                                                    if (composition === undefined) {
                                                                        return grid.cell({ element: h.div.class('overview-cell-empty').attr('role', 'presentation').key(`empty-${rowIndex}-${colIndex}`), index: colIndex });
                                                                    }
                                                                    const ordinal = `Composition ${Labels.format.numeral(slide + 1, count)}`;
                                                                    const caption = Labels.compositionCaption(composition);
                                                                    const isSelected = slide === props.selected;
                                                                    const isFocused = slide === model.focused;
                                                                    const tileBase = h.div
                                                                        .ref(TileRef.at(`${slide}`))
                                                                        .class('overview-tile')
                                                                        .attrs({
                                                                            role: 'gridcell',
                                                                            tabindex: isFocused ? '0' : '-1',
                                                                            'aria-selected': `${isSelected}`,
                                                                            'aria-label': Option.getOrElse(caption, () => ordinal),
                                                                            'data-selected': isSelected ? '' : undefined,
                                                                        })
                                                                        .on('click', OverviewMessage.PickedSlide({ slide }))
                                                                        .on(
                                                                            'keydown',
                                                                            ({ key, alt, ctrl, meta, shift, composing }) => {
                                                                                if (alt || ctrl || meta || shift || composing) {
                                                                                    return;
                                                                                }
                                                                                if (key === 'Enter' || key === ' ') {
                                                                                    return OverviewMessage.PickedSlide({ slide });
                                                                                }
                                                                                const next = nextGridIndex(key, slide, count, cols);
                                                                                return next === undefined || next === slide ? undefined : OverviewMessage.MovedFocus({ index: next });
                                                                            },
                                                                            { preventDefault: true },
                                                                        );
                                                                    const tile = (isSelected ? dialog.initialFocus(tileBase) : tileBase).children(
                                                                        CompositionGrid(h, { active: false, composition, presentation: 'thumbnail', renderMedia: true }),
                                                                        h.div.class('overview-label').children(
                                                                            h.span.class('eyebrow').children(ordinal),
                                                                            Option.match(caption, {
                                                                                onNone: () => undefined,
                                                                                onSome: (text) => h.span(text),
                                                                            }),
                                                                        ),
                                                                    );
                                                                    return grid.cell({ element: h.div.class('overview-cell').attr('role', 'row').key(composition.id), index: colIndex }).children(tile);
                                                                }),
                                                            ),
                                                        ),
                                                    ),
                                                ),
                                            ),
                                    }),
                                ),
                            ),
                        ),
                    ),
            }),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Overview };
