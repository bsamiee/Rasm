import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { Localized } from '@rasm/web-ui/localized';
import { popup } from '@rasm/web-ui/popup';
import { Schema, Struct } from 'effect';
import { UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Drawer, DrawerProps, Menu, MenuProps } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const DrawerPopup = popup(Drawer, DrawerProps.mapFields(Struct.assign(popup.fields)));
const MenuPopup = popup(Menu, MenuProps.mapFields(Struct.assign(popup.fields)));

const fullArea = { position: 'fixed', inset: '0' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Saved: {}, ReceivedRequest: { event: Schema.String }, ChangedOpen: { open: Schema.Boolean } });
const PopupOptions = Schema.Struct({ confirmBeforeClose: Schema.optionalKey(Schema.Boolean), blockedReason: Schema.optionalKey(Schema.String) });

// --- [FIXTURES] ------------------------------------------------------------------------

const Plan = Html.component({ name: 'Plan', props: Schema.Struct({ ...PopupOptions.fields, language: Schema.optionalKey(Schema.String), controlled: Schema.optionalKey(Schema.Boolean) }), model: Schema.Struct({ saves: Schema.Int, requests: Schema.Array(Schema.String), isOpen: Schema.Boolean }), message: Message }).make(
    {
        init: () => ({ saves: 0, requests: [], isOpen: false }),
        subscriptions: () => [Shortcuts({ save: { hotkey: 'Alt+S' } }, () => Message.Saved())],
        update: { Saved: ($) => $.evolve({ saves: (count) => count + 1 }), ReceivedRequest: ($, { event }) => $.evolve({ requests: (requests) => [...requests, event] }), ChangedOpen: ($, { open }) => $.evolve({ isOpen: open }) },
        view: (h, { saves, requests, isOpen }) => {
            const { language = 'en', controlled = false, ...options } = h.props;
            const drawPopup = (name: string, size: string, props: (typeof PopupOptions)['Type'] & { readonly open?: boolean }, inner?: View.Input<typeof Message.Type>) =>
                DrawerPopup(h, {
                    key: name,
                    props,
                    onEmit: { RequestedOpen: () => Message.ReceivedRequest({ event: 'open' }), RequestedClose: ({ reason }) => Message.ReceivedRequest({ event: reason }), Settled: () => undefined, Snapped: () => undefined },
                    view: (drawer) =>
                        h.div.children(
                            drawer.trigger(h.button).children(name),
                            drawer.trigger(h.button.key('second')).children(`${name} again`),
                            drawer
                                .portal(h.div)
                                ?.children(
                                    drawer.backdrop(h.div.style(fullArea)),
                                    drawer
                                        .viewport(h.div.style(fullArea))
                                        .children(
                                            drawer
                                                .popup(h.div.style({ position: 'absolute', inset: 'auto 0 0', blockSize: size, background: 'canvas' }))
                                                .children(drawer.title(h.h2).children(name), h.input.attr('aria-label', `Note on ${name}`), drawer.dismissalStatus(h.output.attr('aria-label', `Notice of ${name}`)), drawer.close(h.button).children(`Close ${name}`), inner),
                                        ),
                                ),
                        ),
                });
            return Localized(h, {
                props: { locale: new Intl.Locale(language) },
                view: (region) =>
                    h.main
                        .attrs(region)
                        .children(
                            drawPopup('Layers', '400px', { ...options, ...(controlled && { open: isOpen }) }, drawPopup('Styles', '200px', { confirmBeforeClose: true })),
                            MenuPopup(h, {
                                props: { items: [{ value: 'copy', label: 'Copy' }] },
                                onEmit: { RequestedOpen: () => undefined, RequestedClose: () => undefined, Settled: () => undefined, Picked: () => undefined, Highlighted: () => undefined, RequestedQuery: () => undefined },
                                view: (menu) => h.div.children(menu.trigger({ element: h.button }).children('Actions'), menu.mounted ? menu.positioner(h.div).children(menu.popup(h.div).children(menu.item({ element: h.div, value: 'copy' }).children('Copy'))) : undefined),
                            }),
                            h.button.on('click', Message.ChangedOpen({ open: !isOpen })).children('Take over'),
                            h.output.attr('aria-label', 'Saves').children(`${saves}`),
                            h.output.attr('aria-label', 'Requests').children(requests.join(' ')),
                        ),
            });
        },
    },
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const PopupCases = Case.make(Plan, { free: {}, asking: { props: { confirmBeforeClose: true } }, blocked: { props: { blockedReason: 'Upload is running' } }, controlled: { props: { controlled: true } }, persian: { props: { confirmBeforeClose: true, language: 'fa' } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PopupCases };
