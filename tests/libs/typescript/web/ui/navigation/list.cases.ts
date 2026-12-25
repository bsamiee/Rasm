import { SearchMatcher } from '@rasm/search/matcher';
import { NavigationList } from '@rasm/web-ui/navigation/list';
import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ ChangedSection: { section: Schema.NullOr(Schema.String) }, Followed: { address: Schema.String } });

// --- [FIXTURES] ------------------------------------------------------------------------

const sections = [
    { id: 'site', label: 'Site', length: 900 },
    { id: 'plan', label: 'Plan', length: 900 },
    { id: 'credits', label: 'Credits', length: 100 },
    { id: 'contact', label: 'Contact', length: 100 },
] as const;

const Report = Html.component({ name: 'Report', props: Schema.Struct({}), model: Schema.Struct({ log: Schema.Array(Schema.String) }), message: Message }).make({
    init: () => ({ log: [] }),
    update: { ChangedSection: ($, { section }) => $.evolve({ log: (log) => Array.append(log, section ?? 'introduction') }), Followed: ($) => $.model },
    view: (h, { log }) =>
        h.div.children(
            h.div
                .style({ position: 'fixed', insetBlockStart: '0', insetInlineEnd: '0' })
                .children(NavigationList(h, { label: 'On this page', links: sections.map(({ id, label }) => ({ label, href: `#${id}` })), onCurrent: (section) => Message.ChangedSection({ section }) }), h.output.attr('aria-label', 'Reports').children(log.join(' '))),
            h.div.style({ blockSize: '900px' }).children('Introduction'),
            sections.map(({ id, label, length }) =>
                h.section
                    .key(id)
                    .attr('id', id)
                    .style({ blockSize: `${length}px` })
                    .children(label),
            ),
        ),
});

const links = [
    { label: 'Home', href: '/' },
    {
        label: 'Work',
        href: '/work',
        folds: 'closed',
        links: [
            { label: 'Houses', href: '/work/houses', description: 'Twelve since 2019' },
            { label: 'Bridges', href: '/work/bridges' },
        ],
    },
    {
        label: 'Tools',
        links: [
            { label: 'Terrain', href: '/tools/terrain' },
            { label: 'Terrace', href: '/tools/ter' },
            { label: 'Downloads', href: '#downloads' },
        ],
    },
    { label: 'Prices', href: '/prices', disabled: 'Opens in spring' },
] as const;

const rank = SearchMatcher.default.rank({ fields: { label: { value: ({ label }: { readonly label: string }) => label } } });

const Site = Html.component({
    name: 'Site',
    props: Schema.Struct({ address: Schema.String, presentation: Schema.Literals(['column', 'bar', 'path']), searches: Schema.optional(Schema.Boolean), dir: Schema.optional(Schema.Literals(['ltr', 'rtl'])) }),
    model: Schema.Struct({ address: Schema.String }),
    message: Message,
}).make({
    init: ({ props: { address } }) => ({ address }),
    update: { Followed: (_, { address }) => ({ address }), ChangedSection: ($) => $.model },
    view: (h, { address }) => {
        const { presentation, searches, dir } = h.props;
        return h.div.attr('dir', dir).children(NavigationList(h, { label: 'Main', links, presentation, current: address, rank: searches === true ? rank : undefined }), h.button.on('click', Message.Followed({ address: '/tools/terrain/maps?at=2' })).children('Follow'));
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ReportCases = Case.make(Report, { report: { props: {} } });

const SiteCases = Case.make(Site, {
    column: { props: { address: '/work/houses/12', presentation: 'column' } },
    bar: { props: { address: '/work', presentation: 'bar' } },
    persian: { props: { address: '/work', presentation: 'bar', dir: 'rtl' } },
    path: { props: { address: '/prices', presentation: 'path' } },
    search: { props: { address: '/', presentation: 'column', searches: true } },
} as const);

const NavigationListCases = { ...ReportCases, ...SiteCases };

// --- [EXPORTS] -------------------------------------------------------------------------

export { NavigationListCases };
