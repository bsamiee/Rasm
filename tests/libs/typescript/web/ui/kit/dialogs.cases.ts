import { Function, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Dialog, Drawer, Menu, ToastProvider, ToastProviderEvents } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const RowMessage = UiSchema.TaggedEnum({ RequestedDeletion: { row: Schema.String }, CancelledDeletion: {}, Deleted: {} });

const LayerMessage = UiSchema.TaggedEnum({ Renaming: {} });

const StepMessage = UiSchema.TaggedEnum({ Went: { step: Schema.NullOr(Schema.Literals(['size', 'name'])) } });

const PanelMessage = UiSchema.TaggedEnum({ Opened: {}, Closed: { reason: Schema.String }, Saved: {}, Pressed: {} });

const SheetMessage = UiSchema.TaggedEnum({ Shown: { open: Schema.Boolean }, Stacked: { above: Schema.Boolean } });

const PostMessage = UiSchema.TaggedEnum({ Posted: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const SheetRows = Html.component({ name: 'SheetRows', model: Schema.Struct({ rows: Schema.Array(Schema.String), confirmedRow: Schema.NullOr(Schema.String) }), message: RowMessage }).make({
    init: () => ({ rows: ['A1', 'A2', 'A3'], confirmedRow: null }),
    update: { RequestedDeletion: ($, { row }) => $.evolve({ confirmedRow: row }), CancelledDeletion: ($) => $.evolve({ confirmedRow: null }), Deleted: ($) => $.evolve({ rows: $.model.rows.filter((row) => row !== $.model.confirmedRow), confirmedRow: null }) },
    view: (h, { rows, confirmedRow }) =>
        h.div.children(
            h.ul.children(rows.map((row) => h.li.key(row).children(h.button.on('click', RowMessage.RequestedDeletion({ row })).children(`Delete ${row}`)))),
            Dialog(h, {
                props: { open: confirmedRow !== null },
                onEmit: { RequestedOpen: () => undefined, RequestedClose: () => RowMessage.CancelledDeletion(), Settled: () => undefined },
                view: (dialog) => h.div.children(dialog.portal(h.div)?.children(dialog.popup(h.div).children(dialog.title(h.h2).children('Delete sheet?'), h.button.on('click', RowMessage.Deleted()).children('Delete')))),
            }),
        ),
});

const SheetSteps = Html.component({ name: 'SheetSteps', model: Schema.Struct({ step: Schema.NullOr(Schema.Literals(['size', 'name'])) }), message: StepMessage }).make({
    init: () => ({ step: null }),
    update: { Went: ($, { step }) => $.evolve({ step }) },
    view: (h, { step }) => {
        const steps = { size: h.button.on('click', StepMessage.Went({ step: 'name' })).children('Next'), name: h.input.attr('aria-label', 'Name') };
        return h.div.children(
            h.button.on('click', StepMessage.Went({ step: 'size' })).children('New sheet'),
            ...(['size', 'name'] as const).map((name) =>
                Dialog(h, {
                    key: name,
                    props: { open: step === name },
                    onEmit: { RequestedOpen: () => undefined, RequestedClose: () => StepMessage.Went({ step: null }), Settled: () => undefined },
                    view: (dialog) => h.div.children(dialog.portal(h.div)?.children(dialog.popup(h.div).children(dialog.title(h.h2).children(`Sheet ${name}`), steps[name]))),
                }),
            ),
        );
    },
});

const LayerMenu = Html.component({ name: 'LayerMenu', model: Schema.Struct({ renaming: Schema.Boolean }), message: LayerMessage }).make({
    init: () => ({ renaming: false }),
    update: { Renaming: ($) => $.set({ renaming: true }) },
    view: (h, { renaming }) =>
        Menu(h, {
            props: { open: true, items: [{ value: 'rename', label: 'Rename' }] },
            onEmit: { Picked: () => LayerMessage.Renaming(), RequestedOpen: () => undefined, RequestedClose: () => undefined, Highlighted: () => undefined, RequestedQuery: () => undefined, Settled: () => undefined },
            view: (menu) =>
                h.div.children(
                    menu.trigger({ element: h.button }).children('Layer'),
                    menu
                        .positioner(h.div)
                        .children(
                            menu
                                .popup(h.div)
                                .children(
                                    menu.item({ element: h.div, value: 'rename', closeOnClick: false }).children('Rename'),
                                    Dialog(h, { props: { open: renaming }, onEmit: () => undefined, view: (dialog) => h.div.children(dialog.portal(h.div)?.children(dialog.popup(h.div).children(dialog.title(h.h2).children('Rename layer'), h.input.attr('aria-label', 'Layer name')))) }),
                                ),
                        ),
                ),
        }),
});

const ExportPanel = Html.component({ name: 'ExportPanel', props: Schema.Struct({ modal: Schema.Boolean, long: Schema.Boolean }), model: Schema.Struct({ open: Schema.Boolean, saving: Schema.Boolean, log: Schema.Array(Schema.String) }), message: PanelMessage }).make({
    init: () => ({ open: false, saving: false, log: [] }),
    update: { Opened: ($) => $.evolve({ open: true }), Closed: ($, { reason }) => $.evolve({ open: false, log: [...$.model.log, reason] }), Saved: ($) => $.evolve({ saving: true }), Pressed: ($) => $.evolve({ log: [...$.model.log, 'page-tool'] }) },
    view: (h, { open, saving, log }) =>
        h.div.children(
            Dialog(h, {
                props: { open, modal: h.props.modal },
                onEmit: { RequestedOpen: () => PanelMessage.Opened(), RequestedClose: ({ reason }) => PanelMessage.Closed({ reason }), Settled: () => undefined },
                view: (dialog) =>
                    h.div.children(
                        dialog.trigger(h.button).children('Export'),
                        dialog.portal(h.div)?.children(
                            h.props.modal ? dialog.backdrop(h.div.attr('data-testid', 'backdrop').style({ position: 'fixed', inset: '0' })) : undefined,
                            dialog.popup(h.div.style({ position: 'fixed', insetInline: '0', insetBlockEnd: '0', blockSize: h.props.long ? '600px' : '160px', overflow: 'auto', background: 'canvas' })).children(
                                dialog.title(h.h2).children('Export'),
                                h.props.long ? h.p.style({ blockSize: '2000px' }).children('Terms') : undefined,
                                h.button
                                    .attr('disabled', saving ? '' : undefined)
                                    .on('click', PanelMessage.Saved())
                                    .children('Save'),
                            ),
                        ),
                    ),
            }),
            h.button.style({ position: 'fixed', insetInlineStart: '400px', insetBlockStart: '325px', inlineSize: '100px', blockSize: '50px' }).on('click', PanelMessage.Pressed()).children('Page tool'),
            h.iframe.attrs({ title: 'Preview', srcdoc: '<input>' }).style({ position: 'fixed', insetInlineStart: '20px', insetBlockStart: '200px', inlineSize: '200px', blockSize: '80px' }),
            h.output.attr('aria-label', 'Reports').children(log.join(' ')),
        ),
});

const LayerSheet = Html.component({
    name: 'LayerSheet',
    props: Schema.Struct({ content: Schema.Literals(['plain', 'list', 'strip', 'tall', 'stack']), direction: Schema.Literals(['up', 'down', 'left']), snapPoints: Schema.optional(Schema.Array(Schema.Finite)), slow: Schema.Boolean, holdExit: Schema.Boolean }),
    model: Schema.Struct({ open: Schema.Boolean, above: Schema.Boolean }),
    message: SheetMessage,
}).make({
    init: () => ({ open: false, above: false }),
    update: { Shown: ($, { open }) => $.evolve({ open }), Stacked: ($, { above }) => $.evolve({ above }) },
    view: (h, { open, above }) => {
        const { content, direction, snapPoints, slow, holdExit } = h.props;
        const moved = { background: 'canvas', overflow: 'hidden', transform: 'translate(var(--drawer-swipe-movement-x), calc(var(--drawer-snap-point-offset) + var(--drawer-swipe-movement-y)))', transition: slow ? 'transform 10s linear' : 'none' };
        const edges = { down: { insetInline: '0', insetBlock: 'auto 0', blockSize: '300px' }, up: { insetInline: '0', insetBlock: '0 auto', blockSize: '300px' }, left: { left: '0', insetBlock: '0', inlineSize: '300px' } };
        const fixed = { position: 'fixed', ...edges[direction] };
        const places = { plain: fixed, list: fixed, strip: fixed, tall: { blockSize: '1400px', marginBlockStart: '200px' }, stack: { ...fixed, blockSize: 'var(--drawer-frontmost-height, auto)' } };
        const inside = {
            plain: () => h.p.children('Layers of this sheet'),
            list: () =>
                h.div
                    .attr('data-testid', 'list')
                    .style({ blockSize: '200px', overflowY: 'auto' })
                    .children(h.div.style({ blockSize: '900px' }).children('Layers')),
            strip: () =>
                h.div
                    .attrs({ 'data-testid': 'strip', dir: 'rtl' })
                    .style({ inlineSize: '200px', overflowX: 'auto' })
                    .children(h.div.style({ inlineSize: '900px', blockSize: '80px' }).children('Layers')),
            tall: () => h.p.children('Layers of this sheet'),
            stack: () =>
                h.div
                    .style({ blockSize: '340px' })
                    .children(
                        h.button.on('click', SheetMessage.Stacked({ above: true })).children('Open styles'),
                        Drawer(h, {
                            key: 'styles',
                            props: { open: above },
                            onEmit: { RequestedOpen: () => undefined, RequestedClose: () => SheetMessage.Stacked({ above: false }), Settled: () => undefined, Snapped: () => undefined },
                            view: (drawer) => h.div.children(drawer.portal(h.div)?.children(drawer.popup(h.div.attr('data-testid', 'styles').style({ ...moved, ...fixed, blockSize: '160px' })).children(h.p.children('Styles of this layer')))),
                        }),
                    ),
        };
        return Drawer(h, {
            key: 'layers',
            props: { open, swipeDirection: direction, snapPoints, holdExit },
            onEmit: { RequestedOpen: () => SheetMessage.Shown({ open: true }), RequestedClose: () => SheetMessage.Shown({ open: false }), Settled: () => undefined, Snapped: () => undefined },
            view: (drawer) =>
                h.div.children(
                    drawer.trigger(h.button).children('Open layers'),
                    drawer
                        .portal(h.div)
                        ?.children(
                            drawer.backdrop(h.div.attr('data-testid', 'backdrop').style({ position: 'fixed', inset: '0' })),
                            drawer.viewport(h.div.attr('data-testid', 'viewport').style({ position: 'fixed', inset: '0', overflowY: content === 'tall' ? 'auto' : 'visible' })).children(drawer.popup(h.div.attr('data-testid', 'layers').style({ ...moved, ...places[content] })).children(inside[content]())),
                        ),
                ),
        });
    },
});

const SavePoster = Html.component({ name: 'SavePoster', model: Schema.Finite, message: PostMessage }).make({
    init: () => 0,
    update: { Posted: ($) => $.set($.model + 1).send(ToastProvider, { _tag: 'RequestedAdd', toast: { id: `sheet-${$.model + 1}`, title: `Sheet ${$.model + 1} saved` } }) },
    view: (h) => h.div.children(h.input.attr('aria-label', 'Note'), h.button.on('click', PostMessage.Posted()).children('Save sheet')),
});

const ToastDesk = Html.component({ name: 'ToastDesk', props: Schema.Struct({ detail: Schema.Boolean }), model: Schema.Struct({ log: Schema.Array(Schema.String) }), message: ToastProviderEvents }).make({
    init: () => ({ log: [] }),
    update: { Dismissed: ($, { id }) => $.evolve({ log: [...$.model.log, id] }) },
    view: (h, { log }) =>
        ToastProvider(h, {
            props: { timeout: 0, swipeDirections: ['right'] },
            onEmit: Function.identity,
            view: (provider) =>
                h.div.children(
                    SavePoster(h, {}),
                    provider
                        .viewport(h.div.style({ inset: 'auto 10px 10px auto', margin: '0', border: '0', overflow: 'visible' }))
                        .children(
                            provider.toasts.map((toast) =>
                                provider
                                    .root({ element: h.div.style({ boxSizing: 'border-box', inlineSize: '260px', height: 'var(--toast-height)', padding: '16px', background: 'canvas', translate: 'var(--toast-swipe-movement-x, 0px)' }), toast })
                                    .children(
                                        provider.content({ element: h.div, toast }).children(provider.title({ element: h.strong, toast }).children(toast.title), h.props.detail ? h.details.children(h.summary.children('Steps'), h.p.style({ blockSize: '80px' }).children('Plot, then file')) : undefined),
                                        provider.close({ element: h.button.attr('aria-label', `Dismiss ${toast.id}`), toast }).children('Dismiss'),
                                    ),
                            ),
                        ),
                    h.button.children('Page end'),
                    h.output.attr('aria-label', 'Reports').children(log.join(' ')),
                ),
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const DialogCases = {
    ...Case.make(SheetRows, { rows: {} } as const),
    ...Case.make(SheetSteps, { steps: {} } as const),
    ...Case.make(LayerMenu, { menu: {} } as const),
    ...Case.make(ExportPanel, { modal: { props: { modal: true, long: false } }, long: { props: { modal: true, long: true } }, beside: { props: { modal: false, long: false } } } as const),
    ...Case.make(LayerSheet, {
        slow: { props: { content: 'plain', direction: 'down', slow: true, holdExit: false } },
        holdExit: { props: { content: 'plain', direction: 'down', slow: false, holdExit: true } },
        top: { props: { content: 'plain', direction: 'up', snapPoints: [100, 300], slow: false, holdExit: false } },
        stack: { props: { content: 'stack', direction: 'down', slow: false, holdExit: false } },
        list: { props: { content: 'list', direction: 'down', slow: false, holdExit: false } },
        strip: { props: { content: 'strip', direction: 'left', slow: false, holdExit: false } },
        tall: { props: { content: 'tall', direction: 'down', slow: false, holdExit: false } },
    } as const),
    ...Case.make(ToastDesk, { toasts: { props: { detail: false } }, detailed: { props: { detail: true } } } as const),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { DialogCases };
