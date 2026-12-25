import { Array, Schema } from 'effect';
import { UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Popover, PreviewCard, Tooltip } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const TipMessage = UiSchema.TaggedEnum({ Shown: { name: Schema.String }, Hidden: { name: Schema.String }, Removed: {} });

const CardMessage = UiSchema.TaggedEnum({ Shown: { open: Schema.Boolean } });

const DetailsMessage = UiSchema.TaggedEnum({ Shown: { row: Schema.NullOr(Schema.String) }, Hidden: {}, Loaded: {}, Removed: {} });

const Row = Schema.Struct({ name: Schema.String, left: Schema.Finite, height: Schema.Finite });

// --- [FIXTURES] ------------------------------------------------------------------------

const SheetTips = Html.component({ name: 'SheetTips', props: Schema.Struct({ width: Schema.Finite, nested: Schema.Boolean }), model: Schema.Struct({ shown: Schema.Array(Schema.String), removed: Schema.Boolean }), message: TipMessage }).make({
    init: () => ({ shown: [], removed: false }),
    update: { Shown: ($, { name }) => $.evolve({ shown: Array.append($.model.shown, name) }), Hidden: ($, { name }) => $.evolve({ shown: Array.filter($.model.shown, (other) => other !== name) }), Removed: ($) => $.evolve({ removed: true }) },
    view: (h, { shown, removed }) => {
        const tip = (name: string, box: { readonly left: string; readonly top: string; readonly width: string; readonly height: string }, inner: () => View.Input<typeof TipMessage.Type>) =>
            Tooltip(h, {
                key: name,
                props: { open: shown.includes(name), side: 'bottom', delay: 5000 },
                onEmit: { RequestedOpen: () => TipMessage.Shown({ name }), RequestedClose: () => TipMessage.Hidden({ name }) },
                view: (tooltip) =>
                    h.span.children(
                        removed ? undefined : tooltip.trigger(h.a.attr('href', '#sheet').style({ position: 'fixed', insetInlineStart: box.left, insetBlockStart: box.top, inlineSize: box.width, blockSize: box.height })).children(name, inner()),
                        tooltip.positioner(h.div).children(tooltip.popup(h.div.class('popup')).children(`About the ${name}`)),
                    ),
            });
        return h.div.children(
            tip('row', { left: '300px', top: '200px', width: `${h.props.width}px`, height: '80px' }, () => (h.props.nested ? tip('action', { left: '400px', top: '210px', width: '80px', height: '30px' }, () => undefined) : undefined)),
            h.button.on('click', TipMessage.Removed()).children('Remove row'),
            h.output.attr('aria-label', 'Shown').children(shown.join(' ')),
        );
    },
});

const SheetCard = Html.component({ name: 'SheetCard', model: Schema.Struct({ open: Schema.Boolean }), message: CardMessage }).make({
    init: () => ({ open: false }),
    update: { Shown: ($, { open }) => $.evolve({ open }) },
    view: (h, { open }) =>
        PreviewCard(h, {
            props: { open },
            onEmit: { RequestedOpen: () => CardMessage.Shown({ open: true }), RequestedClose: () => CardMessage.Shown({ open: false }), Settled: () => undefined },
            view: (card) =>
                h.div.children(
                    card.trigger({ element: h.a.attr('href', '#sheet').style({ position: 'fixed', insetInlineStart: '300px', insetBlockStart: '200px', inlineSize: '80px', blockSize: '30px' }), delay: 5000 }).children('Sheet'),
                    card.portal(h.div)?.children(card.positioner(h.div).children(card.popup(h.div.class('popup')).children('Ground floor'))),
                ),
        }),
});

const RowDetails = Html.component({
    name: 'RowDetails',
    props: Schema.Struct({ rows: Schema.Array(Row), top: Schema.Finite, width: Schema.Finite, side: Schema.optional(Schema.Literals(['top', 'bottom'])), hover: Schema.optional(Schema.Boolean), modal: Schema.optional(Schema.Boolean), resizes: Schema.optional(Schema.Boolean), content: Schema.optional(Schema.Finite) }),
    model: Schema.Struct({ open: Schema.Boolean, row: Schema.NullOr(Schema.String), loaded: Schema.Boolean, removed: Schema.Boolean }),
    message: DetailsMessage,
}).make({
    init: () => ({ open: false, row: null, loaded: false, removed: false }),
    update: { Shown: ($, { row }) => $.evolve({ open: true, row }), Hidden: ($) => $.evolve({ open: false }), Loaded: ($) => $.evolve({ loaded: true }), Removed: ($) => $.evolve({ removed: true }) },
    view: (h, { open, row, loaded, removed }) =>
        Popover(h, {
            props: { open, triggerId: row, side: h.props.side ?? 'bottom', modal: h.props.modal ?? false },
            onEmit: { RequestedOpen: ({ triggerId }) => DetailsMessage.Shown({ row: triggerId }), RequestedClose: () => DetailsMessage.Hidden(), Settled: () => undefined },
            view: (popover) => {
                const height = loaded ? 260 : h.props.rows.find(({ name }) => name === row)?.height;
                const details = h.div.style({ inlineSize: `${h.props.content ?? 150}px`, blockSize: `${height ?? 60}px` }).children(h.button.on('click', DetailsMessage.Loaded()).children('Load drawing'), h.button.on('click', DetailsMessage.Removed()).children('Remove row'), loaded ? 'Drawing A-102' : undefined);
                return h.div.children(
                    ...h.props.rows.map(({ name, left }) =>
                        removed
                            ? undefined
                            : popover.trigger({ element: h.button.attr('id', name).style({ position: 'fixed', insetInlineStart: `${left}px`, insetBlockStart: `${h.props.top}px`, inlineSize: `${h.props.width}px`, blockSize: '30px', padding: '0' }), openOnHover: h.props.hover ?? false, delay: 5000 }).children(name),
                    ),
                    popover.portal(h.div)?.children(popover.positioner(h.div.class('positioner')).children(popover.popup(h.div.class('popup').attr('aria-label', 'Details')).children(h.props.resizes === true ? popover.viewport(h.div).children(details) : details))),
                );
            },
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const walls = { name: 'Walls', left: 300, height: 60 } as const;

const AnchoredCases = {
    ...Case.make(SheetTips, { tooltip: { props: { width: 80, nested: false } }, wideTooltip: { props: { width: 600, nested: false } }, nestedTooltip: { props: { width: 300, nested: true } } } as const),
    ...Case.make(SheetCard, { card: {} } as const),
    ...Case.make(RowDetails, {
        popover: { props: { rows: [walls], top: 200, width: 80 } },
        hoverPopover: { props: { rows: [walls], top: 200, width: 80, hover: true, content: 500 } },
        wideHoverPopover: { props: { rows: [walls], top: 200, width: 600, hover: true } },
        modalPopover: { props: { rows: [walls], top: 200, width: 80, modal: true } },
        lowPopover: { props: { rows: [walls], top: 640, width: 80 } },
        loadingPopover: { props: { rows: [walls], top: 480, width: 80, resizes: true } },
        movingPopover: { props: { rows: [walls, { name: 'Roof', left: 600, height: 220 }], top: 500, width: 80, side: 'top', resizes: true } },
    } as const),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AnchoredCases };
