import { Array, type Schema, Struct } from 'effect';
import type { Component, View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Popover, type PopoverDismissReason, PopoverProps } from 'effect/ui/kit';
import { decorate, type StyleOptions } from '#/decorate';
import { HeadingLevel } from '#/heading-level';
import { popup } from '#/popup';

// --- [TYPES] ---------------------------------------------------------------------------

type Trigger<Msg, R> = Html.Element<Msg, R, Html.EventsOf<'button'>, HTMLButtonElement, 'button'>;

interface SharedOptions<Msg, R> extends StyleOptions, Pick<(typeof PopoverProps)['Type'], 'id' | 'side' | 'align' | 'modal' | 'initialFocus'>, Pick<Schema.Struct.Type<typeof popup.fields>, 'blockedReason' | 'confirmBeforeClose'> {
    readonly key?: string | undefined;
    readonly description?: string | undefined;
    readonly onOpen?: ((open: boolean, reason: PopoverDismissReason) => Msg | undefined) | undefined;
    readonly onSettled?: ((open: boolean) => Msg | undefined) | undefined;
    readonly children: (popover: Component.Headless.Parts<typeof StatefulPopover>) => View.Input<Msg, R>;
}

interface TriggerOptions<Msg, R> extends Pick<(typeof PopoverProps)['Type'], 'anchor'> {
    readonly title?: string | undefined;
    readonly openOn?: 'press' | 'hover' | undefined;
    readonly open?: boolean | undefined;
    readonly trigger?: Trigger<Msg, R> | undefined;
    readonly triggers?: Array.NonEmptyReadonlyArray<Trigger<Msg, R>> | undefined;
}

interface AnchorOptions extends Required<Pick<(typeof PopoverProps)['Type'], 'anchor' | 'open'>> {
    readonly title: string;
    readonly openOn?: never;
    readonly trigger?: never;
    readonly triggers?: never;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const StatefulPopover = decorate(popup(Popover, PopoverProps.mapFields(Struct.assign(popup.fields))));

const OverlayPopover = <Msg, R = never>(h: Html.H<Msg>, options: SharedOptions<Msg, R> & (TriggerOptions<Msg, R> | AnchorOptions)) => {
    const { key, title, description, trigger, triggers = Array.fromNullishOr(trigger), openOn = 'press', blockedReason, confirmBeforeClose = false, onOpen, onSettled, children } = options;
    const isAnchored = triggers.length === 0;
    return HeadingLevel(h, {
        ...(key !== undefined && { key }),
        view: ({ heading }) =>
            StatefulPopover(h, {
                ...(key !== undefined && { key }),
                props: { ...Struct.pick(options, ['id', 'side', 'align', 'modal', 'anchor', 'open', 'blockedReason', 'confirmBeforeClose']), initialFocus: options.initialFocus ?? (isAnchored ? false : undefined) },
                onEmit: { RequestedOpen: () => onOpen?.(true, 'trigger-press'), RequestedClose: ({ reason }) => onOpen?.(false, reason), Settled: ({ open }) => onSettled?.(open) },
                view: (popover) => {
                    const content = popover.mounted ? children(popover) : undefined;
                    return h.span.style({ display: 'contents' }).children(
                        triggers.map((element) => popover.trigger({ element, openOnHover: openOn === 'hover' })),
                        popover
                            .portal(h.div)
                            ?.children(
                                popover
                                    .positioner(h.div)
                                    .children(
                                        popover
                                            .popup(decorate(h.div, 'popup', Struct.pick(options, ['size', 'tone', 'variant', 'density', 'scheme'])).attr('aria-labelledby', title === undefined ? (popover.triggerId ?? undefined) : undefined))
                                            .children(
                                                title === undefined ? undefined : popover.title(heading).children(title),
                                                description === undefined ? undefined : popover.description(h.p).children(description),
                                                triggers.length > 1 ? popover.viewport(h.div).children(content) : content,
                                                blockedReason === undefined && !confirmBeforeClose ? undefined : popover.dismissalStatus(h.output),
                                            ),
                                    ),
                            ),
                    );
                },
            }),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { OverlayPopover };
