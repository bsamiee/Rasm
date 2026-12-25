import { Struct } from 'effect';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { PreviewCard, PreviewCardProps } from 'effect/ui/kit';
import { decorate, type StyleOptions } from '#/decorate';
import { popup } from '#/popup';

// --- [TYPES] ---------------------------------------------------------------------------

interface Options<Msg, R> extends StyleOptions, Pick<(typeof PreviewCardProps)['Type'], 'side' | 'align'> {
    readonly key?: string | undefined;
    readonly open?: boolean | undefined;
    readonly onOpen?: ((open: boolean) => Msg) | undefined;
    readonly trigger: Html.Element<Msg, R, Html.EventsOf<'a'>, HTMLAnchorElement, 'a'>;
    readonly children: () => View.Input<Msg, R>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const StatefulPreviewCard = decorate(popup(PreviewCard, PreviewCardProps.mapFields(Struct.assign(popup.fields))));

const OverlayPreviewCard = <Msg, R = never>(h: Html.H<Msg>, options: Options<Msg, R>) => {
    const { key, trigger, onOpen, children } = options;
    return StatefulPreviewCard(h, {
        ...(key !== undefined && { key }),
        props: Struct.pick(options, ['side', 'align', 'open']),
        onEmit: { RequestedOpen: () => onOpen?.(true), RequestedClose: () => onOpen?.(false), Settled: () => undefined },
        view: (card) =>
            h.span.style({ display: 'contents' }).children(card.trigger({ element: trigger }), card.portal(h.div)?.children(card.positioner(h.div).children(card.popup(decorate(h.div, 'popup', Struct.pick(options, ['size', 'tone', 'variant', 'density', 'scheme']))).children(card.mounted ? children() : undefined)))),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { OverlayPreviewCard };
