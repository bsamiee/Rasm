import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { popup } from '@rasm/web-ui/popup';
import { Schema, Struct } from 'effect';
import { UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Drawer, DrawerProps, Menu, MenuProps } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Saved: {}, Heard: { event: Schema.String }, Took: { open: Schema.Boolean } });

const Given = Schema.Struct({ confirmsEscape: Schema.optionalKey(Schema.Boolean), blocked: Schema.optionalKey(Schema.String) });

// --- [FIXTURES] ------------------------------------------------------------------------

const Sheet = popup(Drawer, DrawerProps.mapFields(Struct.assign(popup.fields)));

const Actions = popup(Menu, MenuProps.mapFields(Struct.assign(popup.fields)));

const fill = { position: 'fixed', inset: '0' } as const;

const Plan = Html.component({ name: 'Plan', props: Schema.Struct({ ...Given.fields, language: Schema.optionalKey(Schema.String), owned: Schema.optionalKey(Schema.Boolean) }), model: Schema.Struct({ saves: Schema.Int, heard: Schema.Array(Schema.String), taken: Schema.Boolean }), message: Message }).make({
    init: () => ({ saves: 0, heard: [], taken: false }),
    subscriptions: () => [Shortcuts({ save: { hotkey: 'Alt+S' } }, () => Message.Saved())],
    update: { Saved: ($) => $.evolve({ saves: (count) => count + 1 }), Heard: ($, { event }) => $.evolve({ heard: (events) => [...events, event] }), Took: ($, { open }) => $.evolve({ taken: open }) },
    view: (h, { saves, heard, taken }) => {
        const { language = 'en', owned = false, ...given } = h.props;
        const sheet = (name: string, size: string, props: (typeof Given)['Type'] & { readonly open?: boolean }, inner?: View.Input<typeof Message.Type>) =>
            Sheet(h, {
                key: name,
                props,
                onEmit: { RequestedOpen: () => Message.Heard({ event: 'open' }), RequestedClose: ({ reason }) => Message.Heard({ event: reason }), Settled: () => undefined, Snapped: () => undefined },
                view: (drawer) =>
                    h.div.children(
                        drawer.trigger(h.button).children(name),
                        drawer.trigger(h.button.key('second')).children(`${name} again`),
                        drawer.portal(h.div)?.children(
                            drawer.backdrop(h.div.style(fill)),
                            drawer.viewport(h.div.style(fill)).children(
                                drawer.popup(h.div.style({ position: 'absolute', inset: 'auto 0 0', blockSize: size, background: 'canvas' })).children(drawer.title(h.h2).children(name), h.input.attr('aria-label', `Note on ${name}`), drawer.cue(h.output.attr('aria-label', `Notice of ${name}`)), drawer.close(h.button).children(`Close ${name}`), inner),
                            ),
                        ),
                    ),
            });
        return LocaleProvider(h, {
            props: { locale: new Intl.Locale(language) },
            view: (region) =>
                h.main.attrs(region).children(
                    sheet('Layers', '400px', { ...given, ...(owned && { open: taken }) }, sheet('Styles', '200px', { confirmsEscape: true })),
                    Actions(h, {
                        props: { items: [{ value: 'copy', label: 'Copy' }] },
                        onEmit: { RequestedOpen: () => undefined, RequestedClose: () => undefined, Settled: () => undefined, Picked: () => undefined, Highlighted: () => undefined, RequestedQuery: () => undefined },
                        view: (menu) => h.div.children(menu.trigger({ element: h.button }).children('Actions'), menu.mounted ? menu.positioner(h.div).children(menu.popup(h.div).children(menu.item({ element: h.div, value: 'copy' }).children('Copy'))) : undefined),
                    }),
                    h.button.on('click', Message.Took({ open: !taken })).children('Take over'),
                    h.output.attr('aria-label', 'Saves').children(`${saves}`),
                    h.output.attr('aria-label', 'Requests').children(heard.join(' ')),
                ),
        });
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const PopupCases = Case.make(Plan, { free: {}, asking: { props: { confirmsEscape: true } }, blocked: { props: { blocked: 'Upload is running' } }, owned: { props: { owned: true } }, persian: { props: { confirmsEscape: true, language: 'fa' } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PopupCases };
