import { Locale } from '@rasm/intl/locale';
import { type Array, Schema, Struct } from 'effect';
import type { Component } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Drawer, type DrawerDismissReason, DrawerEvents, DrawerProps, DrawerSnapPoint } from 'effect/ui/kit';
import { decorate } from '#/decorate';
import { HeadingLevel } from '#/heading-level';
import type { Localized } from '#/localization';
import { type PopupOptions, OverlayDialog } from '#/overlays/dialog';
import { popup } from '#/popup';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Props = DrawerProps.mapFields(Struct.assign(popup.fields));

const ConfirmedDrawer = popup(Drawer, Props);

const SnappingDrawer = Html.component({ name: 'Drawer', props: Props, model: Schema.Struct({ snapPoint: Schema.NullOr(DrawerSnapPoint) }), message: DrawerEvents, events: DrawerEvents, restore: false }).make({
    init: () => ({ snapPoint: null }),
    update: { RequestedOpen: ($, event) => $.set({ snapPoint: null }).emit(event), RequestedClose: ($, event) => $.set($.model).emit(event), Settled: ($, event) => $.set($.model).emit(event), Snapped: ($, event) => $.set({ snapPoint: event.snapPoint }).emit(event) },
    parts: (p, { snapPoint }) => p.child(ConfirmedDrawer, { props: { ...p.props, snapPoint: p.props.snapPoints === undefined ? undefined : (snapPoint ?? p.props.snapPoints[0] ?? null) }, onEmit: (event) => event, parts: (parts) => parts }),
});

const DrawerPopup = decorate(SnappingDrawer);

// --- [TYPES] ---------------------------------------------------------------------------

interface OverlayDrawer<Msg, R = never> extends PopupOptions<Msg, R, DrawerDismissReason, Component.Headless.Parts<typeof ConfirmedDrawer>> {
    readonly side?: 'start' | 'end' | 'top' | 'bottom' | undefined;
    readonly snapPoints?: Array.NonEmptyReadonlyArray<number> | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const getSwipeDirection = (side: 'start' | 'end' | 'top' | 'bottom', isRightToLeft: boolean) => ({ top: 'up', bottom: 'down', start: isRightToLeft ? 'right' : 'left', end: isRightToLeft ? 'left' : 'right' } as const)[side];

const OverlayDrawer = <Msg, R = never>(h: Localized<Msg>, { key, id, trigger, side = 'bottom', snapPoints, blockedReason, confirmBeforeClose, open, onOpen, onSettled, size, tone, variant, density, scheme, ...content }: OverlayDrawer<Msg, R>) =>
    HeadingLevel(h, {
        key,
        view: ({ heading }) =>
            DrawerPopup(h, {
                key,
                props: { id, open, blockedReason, confirmBeforeClose, swipeDirection: getSwipeDirection(side, h.reads.locale !== undefined && Locale.directionOf(h.reads.locale) === 'rtl'), snapPoints },
                onEmit: { RequestedOpen: () => onOpen?.(true, 'trigger-press'), RequestedClose: ({ reason }) => onOpen?.(false, reason), Settled: ({ open: isOpen }) => onSettled?.(isOpen), Snapped: () => undefined },
                view: (drawer) =>
                    h.div
                        .style({ display: 'contents' })
                        .children(
                            trigger === undefined ? undefined : drawer.trigger(trigger),
                            drawer
                                .portal(h.div)
                                ?.children(
                                    drawer.backdrop(h.div),
                                    drawer.viewport(h.div.attr('data-edge', side)).children(drawer.popup(decorate(h.div, 'popup', { size, tone, variant, density, scheme }).attr('data-edge', side)).children(drawer.content(h.div).children(OverlayDialog.drawContent(h, drawer, heading, { ...content, blockedReason })))),
                                ),
                        ),
            }),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { OverlayDrawer };
