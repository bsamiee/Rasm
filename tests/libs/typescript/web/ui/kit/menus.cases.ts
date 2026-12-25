import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Menu, NavigationMenu } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const ROW = { boxSizing: 'border-box', inlineSize: '140px', blockSize: '28px' } as const;

const LAYER = { margin: '0', border: '0', padding: '0' } as const;

const SHARES = ['Mail', 'Link', 'Print', 'Fax'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const EditMessage = UiSchema.TaggedEnum({ Toggled: { open: Schema.Boolean }, Shared: { open: Schema.Boolean }, Picked: { value: Schema.String }, Typed: { query: Schema.String } });

const SiteMessage = UiSchema.TaggedEnum({ Changed: { value: Schema.NullOr(Schema.String) } });

// --- [FIXTURES] ------------------------------------------------------------------------

const EditMenu = Html.component({
    name: 'EditMenu',
    props: Schema.Struct({ kind: Schema.Literals(['command', 'file', 'link']), rows: Schema.Array(Schema.String), filter: Schema.optional(Schema.Boolean), hover: Schema.optional(Schema.Boolean), shareCloseDelay: Schema.optional(Schema.Finite) }),
    model: Schema.Struct({ open: Schema.Boolean, sharing: Schema.Boolean, rows: Schema.Array(Schema.String), query: Schema.String, log: Schema.Array(Schema.String) }),
    message: EditMessage,
}).make({
    init: ({ props }) => ({ open: false, sharing: false, rows: props.rows, query: '', log: [] }),
    update: {
        Toggled: ($, { open }) => $.evolve({ open, log: [...$.model.log, open ? 'open' : 'close'] }),
        Shared: ($, { open }) => $.evolve({ sharing: open }),
        Picked: ($, { value }) => $.evolve({ rows: $.props.kind === 'file' ? $.model.rows.filter((row) => row !== value) : $.model.rows, log: [...$.model.log, `pick ${value}`] }),
        Typed: ($, { query }) => $.evolve({ query }),
    },
    view: (h, { open, sharing, rows, query, log }) => {
        const { kind, filter, hover, shareCloseDelay } = h.props;
        const toItems = (values: readonly string[]) => values.map((value) => ({ value, label: value }));
        const shared = { Picked: ({ value }: { readonly value: string }) => EditMessage.Picked({ value }), Highlighted: () => undefined, Settled: () => undefined };
        return Menu(h, {
            props: { open, modal: false, items: toItems(shareCloseDelay === undefined ? rows : ['Share', ...rows]), openOnHover: hover, delay: 5000, query: filter === true ? query : undefined },
            onEmit: { ...shared, RequestedOpen: () => EditMessage.Toggled({ open: true }), RequestedClose: () => EditMessage.Toggled({ open: false }), RequestedQuery: (event) => EditMessage.Typed({ query: event.query }) },
            view: (menu) =>
                h.div.style({ padding: '40px' }).children(
                    h.input.attr('aria-label', 'Name'),
                    menu.trigger({ element: h.button.style({ inlineSize: '80px', blockSize: '30px' }) }).children('Edit'),
                    menu.positioner(h.div.style(LAYER)).children(
                        menu.popup(h.div.class('popup').attr('aria-label', 'Edit commands')).children(
                            filter === true ? menu.input(h.input.attr('aria-label', 'Filter').style(ROW)) : undefined,
                            shareCloseDelay === undefined
                                ? undefined
                                : Menu(h, {
                                      props: { open: sharing, items: toItems(SHARES), parentItem: 'Share', closeDelay: shareCloseDelay },
                                      onEmit: { ...shared, RequestedOpen: () => EditMessage.Shared({ open: true }), RequestedClose: () => EditMessage.Shared({ open: false }), RequestedQuery: () => undefined },
                                      view: (share) =>
                                          h.div.children(menu.item({ element: share.submenuTrigger(h.div.style(ROW)), value: 'Share' }).children('Share'), share.positioner(h.div.style(LAYER)).children(share.popup(h.div).children(SHARES.map((value) => share.item({ element: h.div.style(ROW), value }).children(value))))),
                                  }),
                            rows.map((value) => (kind === 'link' ? menu.linkItem({ element: h.a.attr('href', `#${value}`).style({ ...ROW, display: 'block' }), value }).children(value) : menu.item({ element: h.div.style(ROW), value, closeOnClick: kind === 'command' }).children(value))),
                        ),
                    ),
                    h.output.attr('aria-label', 'Log').children(log.join(' ')),
                    h.output.attr('aria-label', 'Query').children(query),
                ),
        });
    },
});

const SiteMenu = Html.component({ name: 'SiteMenu', model: Schema.Struct({ value: Schema.NullOr(Schema.String) }), message: SiteMessage }).make({
    init: () => ({ value: null }),
    update: { Changed: ($, { value }) => $.evolve({ value }) },
    view: (h, { value }) =>
        NavigationMenu(h, {
            props: { value, align: 'start', delay: 5000 },
            onEmit: { RequestedOpen: (event) => SiteMessage.Changed({ value: event.value }), RequestedClose: () => SiteMessage.Changed({ value: null }), Settled: () => undefined },
            view: (navigation) =>
                navigation
                    .root(h.nav.attr('aria-label', 'Main'))
                    .children(
                        navigation
                            .list(h.ul.style({ display: 'flex', listStyle: 'none', margin: '40px', padding: '0' }))
                            .children(['Products', 'Solutions', 'Company'].map((name) => navigation.item(h.li.key(name)).children(navigation.trigger({ element: h.button.style({ inlineSize: '90px', blockSize: '30px', padding: '0' }), value: name }).children(name)))),
                        navigation
                            .portal(h.div)
                            ?.children(
                                navigation
                                    .positioner(h.div.style(LAYER))
                                    .children(
                                        navigation
                                            .popup(h.div.style({ inlineSize: '520px', blockSize: '160px' }))
                                            .children(navigation.viewport(h.div).children(['one', 'two', 'three'].map((name) => navigation.link({ element: h.a.key(name).attr('href', `#${name}`).style({ display: 'block' }) }).children(`${navigation.value} ${name}`)))),
                                    ),
                            ),
                    ),
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const commands = ['Copy', 'Paste', 'Delete'] as const;

const MenusCases = {
    ...Case.make(EditMenu, {
        commands: { props: { kind: 'command', rows: commands } },
        hover: { props: { kind: 'command', rows: commands, hover: true } },
        filter: { props: { kind: 'command', rows: commands, filter: true } },
        hoverFilter: { props: { kind: 'command', rows: commands, filter: true, hover: true } },
        files: { props: { kind: 'file', rows: ['one.txt', 'two.txt', 'three.txt'] } },
        links: { props: { kind: 'link', rows: ['Manual', 'Forum'] } },
        share: { props: { kind: 'command', rows: commands, shareCloseDelay: 0 } },
        slowShare: { props: { kind: 'command', rows: commands, shareCloseDelay: 5000 } },
    } as const),
    ...Case.make(SiteMenu, { site: {} } as const),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { MenusCases };
