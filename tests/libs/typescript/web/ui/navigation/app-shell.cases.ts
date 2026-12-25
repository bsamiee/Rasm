import { LocaleProvider } from '@rasm/web-ui/localization';
import { AppShell } from '@rasm/web-ui/navigation/app-shell';
import { Array, Effect, Layer, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Route, Router, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Page = Route.union({ Plans: Route.make('/'), Sections: Route.make('/sections') });

const Message = UiSchema.TaggedEnum({ Navigated: { page: Page } });

// --- [FIXTURES] ------------------------------------------------------------------------

const Drawings = Html.component({
    name: 'Drawings',
    props: Schema.Struct({
        forms: Schema.optionalKey(Schema.NonEmptyArray(Schema.Literals(['expanded', 'rail', 'hidden']))),
        narrow: Schema.optionalKey(Schema.Literals(['drawer', 'bar'])),
        fills: Schema.optionalKey(Schema.Boolean),
        pinned: Schema.optionalKey(Schema.Boolean),
        facts: Schema.optionalKey(Schema.Boolean),
    }),
    model: Page,
    message: Message,
    reads: { locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: () => Page.Plans(),
    subscriptions: ({ model }) => [Router.subscription(Page, model, (page) => Message.Navigated({ page }))],
    update: { Navigated: (_, { page }) => page },
    view: (h, page) => {
        const { forms = ['expanded'], narrow = 'drawer', fills = false, pinned = false, facts = false } = h.props;
        return AppShell(h, {
            path: 'own',
            current: Page.print(page),
            minimum: '20rem',
            fills,
            header: h.h1('Drawings'),
            ...(pinned && { pinned: h.div.style({ padding: '10px' }).children(h.a.attr('href', '#roof').children('Roof')) }),
            sidebars: {
                sheets: {
                    label: 'Sheets',
                    forms,
                    narrow,
                    width: '10rem',
                    children: [
                        h.a
                            .key('plans')
                            .attrs({ href: Page.Plans.href(), 'aria-current': page._tag === 'Plans' ? 'page' : undefined })
                            .children('Plans'),
                        h.a
                            .key('sections')
                            .attrs({ href: Page.Sections.href(), 'aria-current': page._tag === 'Sections' ? 'page' : undefined })
                            .children('Sections'),
                    ],
                },
                ...(facts && { facts: { label: 'Facts', side: 'end' as const, width: '8rem', children: h.p('1:50') } }),
            },
            main: [h.h2(page._tag), h.input.attr('aria-label', 'Note'), ...Array.makeBy(30, (index) => h.p.key(`${index}`).children(`Line ${index}`)), h.h2.attrs({ id: 'roof', tabindex: '-1' }).children('Roof')],
            footer: h.p('Studio'),
        });
    },
});

const layer = Layer.merge(AtomRegistry.layer, Layer.unwrap(Effect.sync(() => Router.memory({ routes: Page }))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const AppShellCases = Case.make(Drawings, {
    sidebar: { props: {}, layer },
    folding: { props: { forms: ['expanded', 'rail', 'hidden'] }, layer },
    bar: { props: { narrow: 'bar' }, layer },
    pinned: { props: { pinned: true }, layer },
    filled: { props: { fills: true, narrow: 'bar' }, layer },
    both: { props: { facts: true, forms: ['expanded', 'rail'] }, layer },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppShellCases };
