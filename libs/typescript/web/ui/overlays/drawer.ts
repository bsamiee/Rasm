import { Locale } from '@rasm/intl/locale';
import { type Array, Schema, Struct } from 'effect';
import { type Component, View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Drawer, type DrawerDismissReason, DrawerEvents, DrawerProps, DrawerSnapPoint } from 'effect/ui/kit';
import { decorate } from '#/decorate';
import type { Localized } from '#/localization';
import { OverlayDialog } from '#/overlays/dialog';
import { popup } from '#/popup';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Props = DrawerProps.mapFields(Struct.assign(popup.fields));

const ConfirmedDrawer = popup(Drawer, Props);

const DrawerPopup = decorate(
    Html.component({ name: 'Drawer', props: Props, model: Schema.Struct({ snapPoint: Schema.NullOr(DrawerSnapPoint) }), message: DrawerEvents, events: Schema.Union([DrawerEvents.cases.RequestedOpen, DrawerEvents.cases.RequestedClose, DrawerEvents.cases.Settled]), restore: false }).make({
        init: () => ({ snapPoint: null }),
        update: { RequestedOpen: ($, event) => $.set({ snapPoint: null }).emit(event), RequestedClose: ($, event) => $.emit(event), Settled: ($, event) => $.emit(event), Snapped: (_, { snapPoint }) => ({ snapPoint }) },
        parts: (p, { snapPoint }) =>
            p.child(ConfirmedDrawer, { props: { ...p.props, snapPoint: snapPoint ?? p.props.snapPoints?.[0] }, onEmit: (event) => event, parts: (parts) => ({ ...parts, popup: View.wrapPart(parts.popup, <B extends View.PartTarget<'div'>>(element: B): ReturnType<B['attr']> => parts.content(parts.popup(element))) }) }),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const OverlayDrawer = <Msg, R = never>(
    h: Localized<Msg>,
    { side = 'bottom', snapPoints, ...options }: OverlayDialog<Msg, R, DrawerDismissReason, Component.Headless.Parts<typeof DrawerPopup>> & { readonly side?: 'start' | 'end' | 'top' | 'bottom' | undefined; readonly snapPoints?: Array.NonEmptyReadonlyArray<number> | undefined },
) => {
    const isRightToLeft = h.reads.locale !== undefined && Locale.directionOf(h.reads.locale) === 'rtl';
    const swipeDirection = ({ top: 'up', bottom: 'down', start: isRightToLeft ? 'right' : 'left', end: isRightToLeft ? 'left' : 'right' } as const)[side];
    return OverlayDialog.drawWith(h, options, { 'data-edge': side }, (child) => DrawerPopup(h, { ...child, props: { ...child.props, swipeDirection, snapPoints } }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { OverlayDrawer };
