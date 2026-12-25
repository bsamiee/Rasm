import { Effect, Schema, Stream, Struct } from 'effect';
import { type Component, Mount, type View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Dialog, type DialogDismissReason, DialogProps } from 'effect/ui/kit';
import { decorate, type StyleOptions } from '#/decorate';
import { HeadingLevel } from '#/heading-level';
import { LocaleProvider, type Localized } from '#/localization';
import { popup } from '#/popup';

// --- [COMPOSITION] ---------------------------------------------------------------------

const DialogPopup = decorate(popup(Dialog, DialogProps.mapFields(Struct.assign(popup.fields))));

// --- [TYPES] ---------------------------------------------------------------------------

type DialogParts = Component.Headless.Parts<typeof DialogPopup>;

interface OverlayDialog<Msg, R = never, Reason = DialogDismissReason, Parts = DialogParts> extends StyleOptions {
    readonly key?: string | undefined;
    readonly id?: string | undefined;
    readonly title: string;
    readonly titleHidden?: boolean | undefined;
    readonly description?: string | undefined;
    readonly trigger?: Html.Element<Msg, R, Html.EventsOf<'button'>, HTMLButtonElement, 'button'> | undefined;
    readonly alert?: boolean | undefined;
    readonly blockedReason?: string | undefined;
    readonly confirmBeforeClose?: boolean | undefined;
    readonly initialFocus?: 'content' | 'close' | undefined;
    readonly open?: boolean | undefined;
    readonly onOpen?: ((open: boolean, reason: Reason | 'trigger-press') => Msg | undefined) | undefined;
    readonly onSettled?: ((open: boolean) => Msg | undefined) | undefined;
    readonly children: (parts: Parts) => View.Input<Msg, R>;
    readonly footer?: ((parts: Parts) => View.Input<Msg, R>) | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const KeyboardScroll = Mount.makeStream('OverlayKeyboardScroll', { args: { label: Schema.String } }, (node: HTMLElement, { label }) =>
    Stream.callback<never>(() =>
        Effect.acquireRelease(
            Effect.sync(() => {
                const attributes = Object.entries({ role: 'group', tabindex: '0', 'aria-label': label });
                const observer = new ResizeObserver((entries) => {
                    const isDrawn = entries.every(({ target, contentRect }) => target !== node || contentRect.width > 0);
                    const needsFocus = isDrawn && node.scrollHeight > node.clientHeight && node.querySelector('a[href], button, input, select, textarea, [tabindex]') === null;
                    attributes.forEach(([name, value]) => {
                        (needsFocus ? node.setAttribute.bind(node, name, value) : node.removeAttribute.bind(node, name))();
                    });
                });
                [node, ...node.children].forEach((element) => {
                    observer.observe(element);
                });
                return observer;
            }),
            (observer) =>
                Effect.sync(() => {
                    observer.disconnect();
                }),
        ),
    ),
);

const drawWith = <Msg, R, Reason, Parts extends DialogParts>(
    h: Localized<Msg>,
    { key, id, title, titleHidden = false, description, trigger, alert = false, blockedReason, confirmBeforeClose, initialFocus = 'content', open, onOpen, onSettled, children, footer, size, tone, variant, density, scheme }: OverlayDialog<Msg, R, Reason, Parts>,
    attributes: Readonly<Record<`data-${string}`, string>>,
    drawPopup: (child: {
        readonly props: Component.Props<typeof DialogPopup>;
        readonly onEmit: { readonly RequestedOpen: () => Msg | undefined; readonly RequestedClose: (event: { readonly reason: Reason | 'trigger-press' }) => Msg | undefined; readonly Settled: (event: { readonly open: boolean }) => Msg | undefined };
        readonly view: (parts: Parts) => View.Content<Msg, R>;
    }) => View.Child<Msg, R>,
) =>
    HeadingLevel(h, {
        key,
        view: ({ heading }) =>
            drawPopup({
                props: { id, open, blockedReason, confirmBeforeClose, ...(alert && { modal: true, disablePointerDismissal: true }) },
                onEmit: { RequestedOpen: () => onOpen?.(true, 'trigger-press'), RequestedClose: ({ reason }) => onOpen?.(false, reason), Settled: (event) => onSettled?.(event.open) },
                view: (parts) =>
                    h.div.style({ display: 'contents' }).children(
                        trigger === undefined ? undefined : parts.trigger(trigger),
                        parts.portal(h.div)?.children(
                            parts.backdrop(h.div),
                            parts.viewport(h.div.attrs(attributes)).children(
                                parts
                                    .popup(decorate(h.div, 'popup', { size, tone, variant, density, scheme }).attrs(attributes))
                                    .forward((node) => (alert ? node.attr('role', 'alertdialog') : node))
                                    .children(
                                        parts.title(titleHidden ? heading.attr('data-visually-hidden', '') : heading).children(title),
                                        description === undefined ? undefined : parts.description(h.p).children(description),
                                        h.div
                                            .class('part-overlay-body')
                                            .onMount(KeyboardScroll({ label: title }))
                                            .children(children(parts)),
                                        parts.dismissalStatus(h.output),
                                        footer === undefined ? undefined : h.footer.class('part-overlay-footer').children(footer(parts)),
                                        alert
                                            ? undefined
                                            : decorate(parts.close(initialFocus === 'close' ? parts.initialFocus(h.button) : h.button), 'button', { variant: 'ghost', size: 's' })
                                                  .attr('aria-disabled', blockedReason === undefined ? undefined : 'true')
                                                  .children(LocaleProvider.text(h.reads.locale).close),
                                    ),
                            ),
                        ),
                    ),
            }),
    });

const draw = <Msg, R = never>(h: Localized<Msg>, { placement = 'center', narrow = 'bottom', ...options }: OverlayDialog<Msg, R> & { readonly placement?: 'center' | 'top' | 'full' | undefined; readonly narrow?: 'bottom' | 'full' | undefined }) =>
    drawWith(h, options, { 'data-placement': placement, 'data-narrow': narrow }, (child) => DialogPopup(h, child));

const OverlayDialog = Object.assign(draw, { drawWith });

// --- [EXPORTS] -------------------------------------------------------------------------

export { OverlayDialog };
