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

type Parts = Component.Headless.Parts<typeof DialogPopup>;

interface PopupOptions<Msg, R = never, Reason extends string = DialogDismissReason, ContentParts = Parts> extends StyleOptions {
    readonly key?: string | undefined;
    readonly id?: string | undefined;
    readonly title: string;
    readonly titleHidden?: boolean | undefined;
    readonly description?: string | undefined;
    readonly trigger?: Html.Element<Msg, R, Html.EventsOf<'button'>, HTMLButtonElement, 'button'> | undefined;
    readonly blockedReason?: string | undefined;
    readonly confirmBeforeClose?: boolean | undefined;
    readonly initialFocus?: 'content' | 'close' | undefined;
    readonly open?: boolean | undefined;
    readonly onOpen?: ((open: boolean, reason: Reason) => Msg | undefined) | undefined;
    readonly onSettled?: ((open: boolean) => Msg | undefined) | undefined;
    readonly children: (parts: ContentParts) => View.Input<Msg, R>;
    readonly footer?: ((parts: ContentParts) => View.Input<Msg, R>) | undefined;
}

interface OverlayDialog<Msg, R = never> extends PopupOptions<Msg, R> {
    readonly placement?: 'center' | 'top' | 'full' | undefined;
    readonly narrow?: 'bottom' | 'full' | undefined;
    readonly alert?: boolean | undefined;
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

const drawContent = <Msg, R, ContentParts extends Pick<Parts, 'title' | 'description' | 'close' | 'initialFocus' | 'dismissalStatus'>>(
    h: Localized<Msg>,
    parts: ContentParts,
    heading: Component.Headless.Parts<typeof HeadingLevel>['heading'],
    { title, titleHidden = false, description, blockedReason, initialFocus = 'content', children, footer, hasClose = true }: Pick<PopupOptions<Msg, R, string, ContentParts>, 'title' | 'titleHidden' | 'description' | 'blockedReason' | 'initialFocus' | 'children' | 'footer'> & { readonly hasClose?: boolean | undefined },
): View.Input<Msg, R> => [
    parts.title(titleHidden ? heading.attr('data-visually-hidden', '') : heading).children(title),
    description === undefined ? undefined : parts.description(h.p).children(description),
    h.div
        .class('part-overlay-body')
        .onMount(KeyboardScroll({ label: title }))
        .children(children(parts)),
    parts.dismissalStatus(h.output),
    footer === undefined ? undefined : h.footer.class('part-overlay-footer').children(footer(parts)),
    hasClose
        ? decorate(parts.close(initialFocus === 'close' ? parts.initialFocus(h.button) : h.button), 'button', { variant: 'ghost', size: 's' })
              .attr('aria-disabled', blockedReason === undefined ? undefined : 'true')
              .children(LocaleProvider.text(h.reads.locale).close)
        : undefined,
];

const drawDialog = <Msg, R = never>(h: Localized<Msg>, { key, id, trigger, placement = 'center', narrow = 'bottom', alert = false, blockedReason, confirmBeforeClose, open, onOpen, onSettled, size, tone, variant, density, scheme, ...content }: OverlayDialog<Msg, R>) =>
    HeadingLevel(h, {
        key,
        view: ({ heading }) =>
            DialogPopup(h, {
                key,
                props: { id, open, blockedReason, confirmBeforeClose, ...(alert && { modal: true, disablePointerDismissal: true }) },
                onEmit: { RequestedOpen: () => onOpen?.(true, 'trigger-press'), RequestedClose: ({ reason }) => onOpen?.(false, reason), Settled: ({ open: isOpen }) => onSettled?.(isOpen) },
                view: (dialog) => {
                    const surface = decorate(h.div, 'popup', { size, tone, variant, density, scheme }).attrs({ 'data-placement': placement, 'data-narrow': narrow });
                    return h.div.style({ display: 'contents' }).children(
                        trigger === undefined ? undefined : dialog.trigger(trigger),
                        dialog.portal(h.div)?.children(
                            dialog.backdrop(h.div),
                            dialog.viewport(h.div.attrs({ 'data-placement': placement, 'data-narrow': narrow })).children(
                                dialog
                                    .popup(surface)
                                    .forward((node) => (alert ? node.attr('role', 'alertdialog') : node))
                                    .children(drawContent(h, dialog, heading, { ...content, blockedReason, hasClose: !alert })),
                            ),
                        ),
                    );
                },
            }),
    });

const OverlayDialog = Object.assign(drawDialog, { drawContent });

// --- [EXPORTS] -------------------------------------------------------------------------

export { type PopupOptions, OverlayDialog };
