import { Session } from '@rasm/web-hosting/auth/session';
import { AppearancePreference } from '@rasm/web-ui/appearance/preference';
import { Icon } from '@rasm/web-ui/display/icon';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { AppShell } from '@rasm/web-ui/navigation/app-shell';
import { OverlayDialog } from '@rasm/web-ui/overlays/dialog';
import { OverlayTooltip } from '@rasm/web-ui/overlays/tooltip';
import { Array, Effect, Match, Option, Record, Schema, Stream, UndefinedOr } from 'effect';
import { Command, Component, Head, Renderer, Router, Subscription, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlHead } from 'effect/ui/html';
import { Button, DialogTrigger } from 'effect/ui/kit';
import { ArrowDown, ArrowUp, Plus } from 'lucide';
import { PlacementFigure } from '#/media/placement-figure';
import { MediaStatus } from '#/media/status';
import { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import { Placement } from '#/model/placement';
import { Portfolio } from '#/model/portfolio';
import { EntrySection } from '#/site/entry-section';
import { SiteRoute } from '#/site/route';
import { WorkIndex } from '#/site/work-index';

// --- [VALUES] --------------------------------------------------------------------------

const LARGE_CARD_WIDTH = 1200;

const slots = ['first', 'second'] as const;

const work = SiteRoute.Work();
const topHref = `${SiteRoute.print(work)}#top`;
const workHref = `${SiteRoute.print(work)}#work`;

const RootRef = Html.ref('SitePage', 'div');
const OpenerRef = Html.ref('EditorOpener', 'button');
const focusOpener = HtmlCommand.Focus.make({ ref: OpenerRef, options: { preventScroll: true } }).pipe(Command.asNoop);

// --- [TYPES] ---------------------------------------------------------------------------

const { project, composition, picture } = SiteRoute.routes.Work.search;

const PageProps = Schema.Struct({ origin: Schema.String, published: Portfolio.Document, route: SiteRoute, session: Session.State });

const PageModel = Schema.Struct({
    route: SiteRoute,
    selections: Schema.Record(Portfolio.Entry.fields.id, Portfolio.Composition.fields.id),
    revised: Schema.NullOr(Portfolio.Document),
    preview: Schema.NullOr(Portfolio.Document),
    editor: Schema.Struct({ loaded: Schema.Boolean, attempt: Schema.Int }),
    overviewed: Schema.NullOr(Portfolio.Entry.fields.id),
    picture,
    pushed: Schema.Boolean,
});

const PageMessage = UiSchema.TaggedEnum({
    Arrived: { route: SiteRoute, landing: Schema.Boolean },
    Navigated: { route: SiteRoute },
    FollowedSection: { route: SiteRoute, section: Schema.String },
    PickedEntry: { href: Schema.String },
    RestedEntry: { visibleId: project },
    LeftEntry: { visibleId: project },
    SelectedComposition: { project: Portfolio.Entry.fields.id, composition },
    OpenedContactSheet: { project: Portfolio.Entry.fields.id, composition },
    OpenedPicture: { project, composition, slot: Schema.Int },
    OpenedHero: {},
    OpenedEditor: {},
    RetriedEditor: {},
    ClosedLayer: {},
    Published: { published: Portfolio.Document },
    Previewed: { preview: Portfolio.Document },
    ReturnedToPublished: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const activeDocument = (model: typeof PageModel.Type, props: typeof PageProps.Type) => model.preview ?? model.revised ?? props.published;

const searched = SiteRoute.match({ Work: ({ search }) => search, NotFound: (): (typeof work)['search'] => ({}) });

const select = (selections: (typeof PageModel.Type)['selections'], route: typeof SiteRoute.Type) => {
    const { project: entry, composition: compositionId } = searched(route);
    return entry === undefined ? selections : { ...Record.remove(selections, entry), ...(compositionId !== undefined && { [entry]: compositionId }) };
};

const layerOf = (route: typeof SiteRoute.Type) => {
    const { project: entry, overview, edit, picture: named } = searched(route);
    const overviewed = overview === undefined ? null : (entry ?? null);
    const viewed = named === 'hero' || entry !== undefined ? named : undefined;
    return { editing: edit !== undefined, overviewed, picture: viewed, open: edit !== undefined || overviewed !== null || viewed !== undefined };
};

const slotOf = (viewed: (typeof PageModel.Type)['picture']) => Array.findFirstIndex(slots, (slot) => slot === viewed).pipe(Option.getOrUndefined);

const showLayer = (model: typeof PageModel.Type, route: typeof SiteRoute.Type) => {
    const { editing, overviewed, picture: viewed, open } = layerOf(route);
    return { editor: { ...model.editor, loaded: model.editor.loaded || editing }, overviewed: overviewed ?? model.overviewed, picture: viewed, pushed: model.pushed && (open || !layerOf(model.route).open) };
};

const closeLayer = ({ pushed }: typeof PageModel.Type) => (pushed ? Router.Back.make() : Router.patchSearch(SiteRoute, work, { edit: undefined, overview: undefined, picture: undefined })).pipe(Command.asNoop);

const committed = <A>(read: () => A) =>
    Effect.map(
        Renderer.Refs.use(({ lookup }) => lookup(RootRef)),
        read,
    );

const followedSections = Subscription.make(
    'followedSections',
    Stream.unwrap(
        Router.Router.useSync(({ changes }) =>
            changes.pipe(
                Stream.map(({ url, hash }) =>
                    Option.filter(SiteRoute.parse(url), (route) => hash.length > 1 && (searched(route).project !== undefined || !Option.exists(SiteRoute.fromFragment(hash), (linked) => searched(linked).project !== undefined))).pipe(Option.map((route) => PageMessage.FollowedSection({ route, section: hash.slice(1) }))),
                ),
                Stream.filter(Option.isSome),
                Stream.map(({ value }) => value),
            ),
        ),
    ),
);

const Arrive = Command.make('SitePage.Arrive', { args: { route: SiteRoute } }, ({ route }) =>
    committed(() => {
        const [visit] = performance.getEntriesByType('navigation');
        const moved = Option.filter(SiteRoute.fromFragment(location.hash), (linked) => searched(linked).project !== undefined);
        return PageMessage.Arrived({ route: Option.getOrElse(moved, () => route), landing: Option.isSome(moved) || (visit instanceof PerformanceNavigationTiming && visit.type === 'navigate') });
    }),
);

const Reach = Command.make('SitePage.Reach', { args: { section: Schema.String, focus: Schema.optional(Schema.String) } }, ({ section, focus }) =>
    committed(() => {
        const followed = focus !== undefined && getComputedStyle(document.documentElement).getPropertyValue('--motion-scroll') === 'smooth';
        document.getElementById(section)?.scrollIntoView({ behavior: followed ? 'smooth' : 'instant' });
        (focus === undefined ? undefined : document.getElementById(focus))?.focus({ preventScroll: true });
        return Component.noop;
    }),
);

const Rest = Command.make('SitePage.Rest', { args: { current: project, visibleId: project } }, ({ current, visibleId }) =>
    committed(() => {
        const title = current === undefined ? undefined : document.getElementById(SiteRoute.heading({ id: current }))?.getBoundingClientRect();
        return title !== undefined && title.bottom > 0 && title.top < innerHeight ? Component.noop : PageMessage.LeftEntry({ visibleId });
    }),
);

const pictured = Match.type<typeof Placement.Type>().pipe(
    Match.when({ kind: 'image' }, ({ asset }): readonly (typeof Asset.cases.image.Type)[] => [asset]),
    Match.when({ kind: 'video' }, ({ poster }) => Array.fromNullishOr(poster)),
    Match.orElse(() => []),
);

const card = (placement: typeof Placement.Type) =>
    pictured(placement).map((image) => {
        const sizes = [...(image.renditions ?? []), image].toSorted((a, b) => a.width - b.width);
        const cardSize = sizes.find((size) => size.width >= LARGE_CARD_WIDTH) ?? image;
        const { width } = cardSize;
        return { href: Asset.href(image, cardSize === image ? undefined : width), width, height: Math.round((width * image.height) / image.width), alt: Placement.describe(placement) };
    });

const describe = (portfolio: Portfolio, route: typeof SiteRoute.Type, origin: string) => {
    const site = portfolio.name ?? Labels.siteName;
    const introduction = portfolio.introduction ?? 'Selected architectural projects and studies';
    return SiteRoute.match(route, {
        NotFound: () => [Head.title(Labels.joinDetails(['Page not found', site])), HtmlHead.meta({ name: 'description', content: introduction })],
        Work: ({ search }) => {
            const entry = portfolio.entries.find(({ id }) => id === search.project);
            const title = Labels.joinDetails(entry === undefined ? [site, 'Architecture'] : [Portfolio.Entry.label(entry), site]);
            const description = entry?.description ?? introduction;
            const address = new URL(SiteRoute.Work.href({ search: { project: entry?.id } }), origin).href;
            const [sharedImage] = [...Array.fromNullishOr(entry?.cover), ...(entry?.compositions.flatMap(({ items }) => items) ?? []), ...Array.fromNullishOr(portfolio.hero)].flatMap(card);
            const shared: Record.ReadonlyRecord<string, string> = {
                'og:type': 'website',
                'og:site_name': site,
                'og:title': title,
                'og:description': description,
                'og:url': address,
                ...(sharedImage !== undefined && { 'og:image': new URL(sharedImage.href, origin).href, 'og:image:width': `${sharedImage.width}`, 'og:image:height': `${sharedImage.height}`, 'og:image:alt': sharedImage.alt }),
            };
            return [
                Head.title(title),
                HtmlHead.meta({ name: 'description', content: description }),
                HtmlHead.link({ rel: 'canonical', href: address }),
                HtmlHead.meta({ name: 'twitter:card', content: sharedImage === undefined ? 'summary' : 'summary_large_image' }),
                ...Record.collect(shared, (property, content) => HtmlHead.meta({ property, content })),
            ];
        },
    });
};

const LazyEditor = Component.lazy('EditorPanel', () => import('#/editor/panel').then((module) => module.EditorPanel));

const LazyAppearanceChoice = Component.lazy('AppearanceChoice', () => import('#/site/appearance-choice').then((module) => module.AppearanceChoice));

// --- [COMPOSITION] ---------------------------------------------------------------------

const SitePage = Html.component({ name: 'SitePage', props: PageProps, model: PageModel, message: PageMessage, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: ($) => $.set({ route: $.props.route, selections: select({}, $.props.route), revised: null, preview: null, editor: { loaded: false, attempt: 0 }, overviewed: null, picture: undefined, pushed: false }).run(Arrive.make({ route: $.props.route })),
    head: ({ model, props }) => describe(activeDocument(model, props).portfolio, model.route, props.origin),
    subscriptions: ({ model }) => [Router.subscription(SiteRoute, model.route, (route) => PageMessage.Navigated({ route })), followedSections],
    update: {
        Arrived: ($, { route, landing }) => {
            const { project: entry, edit } = searched(route);
            return $.evolve(showLayer($.model, route)).run(...(landing && entry !== undefined ? [Router.replace(SiteRoute, route, { scroll: false }).pipe(Command.asNoop), Reach.make({ section: SiteRoute.anchor({ id: entry }) })] : []), ...(edit === undefined ? [] : [focusOpener]));
        },
        Navigated: ($, { route }) => $.evolve({ route, selections: (selections) => select(selections, route), ...showLayer($.model, route) }),
        FollowedSection: ($, { route, section }) => {
            const { project: entry } = searched(route);
            return $.run(Router.replace(SiteRoute, route, { scroll: false }).pipe(Command.asNoop), Reach.make({ section, focus: entry !== undefined && section === SiteRoute.anchor({ id: entry }) ? SiteRoute.heading({ id: entry }) : section }));
        },
        PickedEntry: ($, { href }) => $.run(Router.Retry.make({ attempt: { _tag: 'Navigate', href, replace: false, scroll: false } }).pipe(Command.asNoop)),
        RestedEntry: ($, { visibleId }) => {
            const { project: current } = searched($.model.route);
            return $.run(Rest.make({ current, visibleId }));
        },
        LeftEntry: ($, { visibleId }) =>
            $.model.pushed || layerOf($.model.route).open
                ? $.model
                : $.run(Router.replace(SiteRoute, SiteRoute.Work({ search: { project: visibleId, composition: UndefinedOr.map(visibleId, (id) => $.model.selections[id]) } }), { scroll: false }).pipe(Command.asNoop)),
        SelectedComposition: ($, { project: entry, composition: compositionId }) => $.run(Router.patchSearch(SiteRoute, work, { project: entry, composition: compositionId, overview: undefined }, { history: layerOf($.model.route).overviewed === null ? 'push' : 'replace' }).pipe(Command.asNoop)),
        OpenedContactSheet: ($, { project: entry, composition: compositionId }) => $.evolve({ pushed: true }).run(Router.patchSearch(SiteRoute, work, { project: entry, composition: compositionId, overview: 'true' }, { history: 'push' }).pipe(Command.asNoop)),
        OpenedPicture: ($, { slot, ...search }) => $.evolve({ pushed: true }).run(Router.patchSearch(SiteRoute, work, { ...search, picture: slots[slot] }, { history: 'push' }).pipe(Command.asNoop)),
        OpenedHero: ($) => $.evolve({ pushed: true }).run(Router.patchSearch(SiteRoute, work, { picture: 'hero' }, { history: 'push' }).pipe(Command.asNoop)),
        OpenedEditor: ($) => $.evolve({ pushed: true }).run(focusOpener, Router.patchSearch(SiteRoute, work, { edit: 'true' }, { history: 'push' }).pipe(Command.asNoop)),
        RetriedEditor: ($) => $.evolve({ editor: { loaded: true, attempt: $.model.editor.attempt + 1 } }),
        ClosedLayer: ($) => $.evolve({ pushed: false }).run(closeLayer($.model)),
        Published: ($, { published }) => $.evolve({ revised: published, preview: null }),
        Previewed: ($, { preview }) => $.evolve({ preview, pushed: false }).run(closeLayer($.model)),
        ReturnedToPublished: ($) => $.evolve({ preview: null }),
    },
    view: (h, model) => {
        const { session } = h.props;
        const { portfolio } = activeDocument(model, h.props);
        const { project: active } = searched(model.route);
        const { editing, overviewed } = layerOf(model.route);
        const hasEntries = portfolio.entries.length > 0;
        const popupId = h.id('editor');
        const sheet = overviewed === null ? 'closed' : 'open';
        const workTitleId = h.id('work-title');
        const workSection = h.section.class('site-work').attrs({ id: 'work', tabindex: '-1', 'aria-labelledby': workTitleId });
        return h.div
            .ref(RootRef)
            .attr('data-scroll', 'false')
            .children(
                OverlayTooltip(h, {}),
                AppShell(h, {
                    header: h.div
                        .class('site-header')
                        .attrs({ id: 'top', tabindex: '-1', 'data-row': 'between' })
                        .children(
                            h.a
                                .class('site-name')
                                .attrs({ 'data-row': '', href: topHref })
                                .children(portfolio.name ?? Labels.siteName, Icon(h, Plus)),
                            model.route._tag === 'Work' &&
                                (
                                    {
                                        allowed: () => [
                                            DialogTrigger(h, { element: h.button.ref(OpenerRef).class('quiet-link'), props: { open: editing, popupId }, onPress: editing ? PageMessage.ClosedLayer() : PageMessage.OpenedEditor() }).children('Edit portfolio'),
                                            model.editor.loaded &&
                                                LazyEditor(h, {
                                                    key: `${popupId}-${model.editor.attempt}`,
                                                    props: { open: editing, popupId, published: (model.revised ?? h.props.published).portfolio },
                                                    onEmit: { Published: PageMessage.Published, Previewed: PageMessage.Previewed, RequestedClose: () => PageMessage.ClosedLayer() },
                                                    fallback: (result) =>
                                                        result._tag === 'Failure'
                                                            ? OverlayDialog(h, {
                                                                  key: 'editor-error-dialog',
                                                                  open: editing,
                                                                  id: popupId,
                                                                  title: 'Editor failed to open',
                                                                  description: 'Published portfolio is unaffected',
                                                                  onOpen: () => PageMessage.ClosedLayer(),
                                                                  children: () => MediaStatus.retry(h, { attempt: model.editor.attempt, onRetry: PageMessage.RetriedEditor() }),
                                                              })
                                                            : h.output.class('entry-empty').attr('data-surface', 'canvas').children('Opening editor…'),
                                                }),
                                        ],
                                        signedIn: () => h.a.class('quiet-link').attrs({ href: Session.paths.signOut, rel: 'external' }).children('Sign out'),
                                        signedOut: () =>
                                            h.a
                                                .class('quiet-link')
                                                .attrs({ href: Session.signInHref(SiteRoute.Work.href({ search: { edit: 'true' } })), rel: 'external' })
                                                .children('Owner sign-in'),
                                    } as const
                                )[session](),
                        ),
                    ...SiteRoute.match(model.route, {
                        NotFound: () => ({
                            main: h.div
                                .class('site-content')
                                .children(workSection.children(h.h1.class('work-title').attr('id', workTitleId).children('Page not found'), h.p.class('hint').children('Nothing is published at this address'), h.a.class('plain-link').attr('href', workHref).children('See the work', Icon(h, ArrowDown)))),
                        }),
                        Work: () => ({
                            pinned: h.div.class('sticky-bar').children(
                                model.preview === null
                                    ? undefined
                                    : h.div
                                          .class('preview-bar', 'caption')
                                          .attrs({ 'data-row': '', 'data-surface': 'inverse' })
                                          .children(
                                              h.span('Private draft preview'),
                                              Button(h, { onPress: PageMessage.OpenedEditor() }).class('button', 'button-outline').children('Continue editing'),
                                              Button(h, { onPress: PageMessage.ReturnedToPublished() }).class('button', 'button-ghost').children('Return to published'),
                                          ),
                                WorkIndex(h, { entries: portfolio.entries, active, workHref, href: (entry) => SiteRoute.entry(entry, model.selections[entry.id]), onPick: (href) => PageMessage.PickedEntry({ href }), onRest: (visibleId) => PageMessage.RestedEntry({ visibleId }) }),
                            ),
                            main: h.div.class('site-content').children(
                                active === undefined || portfolio.entries.some(({ id }) => id === active) ? undefined : h.p.class('missing-project', 'caption').attr('data-surface', 'panel').children('This project is not published'),
                                h.section.class('site-introduction').children(
                                    h.div
                                        .class('introduction-text')
                                        .children(
                                            h.h1.class('site-title').children('Selected', h.br, h.span('work', h.span.class('accent').children('.'))),
                                            h.div.attr('data-stack', '').children(portfolio.introduction === undefined ? undefined : h.p.class('lead').children(portfolio.introduction), hasEntries ? h.a.class('plain-link', 'caption').attr('href', workHref).children('View work', Icon(h, ArrowDown)) : undefined),
                                        ),
                                    portfolio.hero === undefined
                                        ? h.div.class('hero-placeholder').attrs({ 'data-center': '', 'data-surface': 'panel' }).children(h.span.class('eyebrow', 'meta').children('Hero placement'), Icon(h, Plus))
                                        : h.div
                                              .class('hero-media')
                                              .attr('data-center', '')
                                              .children(
                                                  PlacementFigure(h, {
                                                      key: `hero-${portfolio.hero.asset.id}`,
                                                      props: { active: true, placement: portfolio.hero, presentation: 'expandable', priority: true, open: model.picture === 'hero' },
                                                      onEmit: { RequestedOpen: () => PageMessage.OpenedHero(), RequestedClose: () => PageMessage.ClosedLayer() },
                                                  }),
                                              ),
                                ),
                                workSection.attr('data-populated', hasEntries ? '' : undefined).children(
                                    h.div(
                                        h.h2
                                            .class(hasEntries ? 'caption' : 'work-title')
                                            .attr('id', workTitleId)
                                            .children('Projects and studies'),
                                    ),
                                    portfolio.entries.map((entry) =>
                                        EntrySection(h, {
                                            key: entry.id,
                                            props: { entry, selected: model.selections[entry.id], overview: model.overviewed === entry.id ? sheet : 'idle', slot: active === entry.id ? slotOf(model.picture) : undefined },
                                            onEmit: { SelectedComposition: PageMessage.SelectedComposition, OpenedContactSheet: PageMessage.OpenedContactSheet, OpenedPicture: PageMessage.OpenedPicture, ClosedLayer: () => PageMessage.ClosedLayer() },
                                            fallback: () =>
                                                h.section
                                                    .class('entry-section')
                                                    .attr('id', SiteRoute.anchor(entry))
                                                    .children(
                                                        h.h3
                                                            .class('entry-title')
                                                            .attrs({ id: SiteRoute.heading(entry), tabindex: '-1' })
                                                            .children(Portfolio.Entry.label(entry)),
                                                        h.p.attr('role', 'alert').children('This entry could not be shown'),
                                                    ),
                                        }),
                                    ),
                                    hasEntries ? undefined : h.div.class('work-empty').children(h.h3('No work published yet')),
                                ),
                            ),
                            footer: h.div.class('site-content').children(
                                h.div
                                    .class('site-footer', 'caption')
                                    .attr('data-row', 'between')
                                    .children(
                                        portfolio.name === undefined ? undefined : h.span(portfolio.name),
                                        portfolio.email === undefined ? undefined : h.a.class('plain-link').attr('href', `mailto:${portfolio.email}`).children('Contact'),
                                        AppearancePreference(h, { key: 'appearance', slots: { content: LazyAppearanceChoice(h, { key: 'choice' }) } }),
                                        h.a.class('plain-link').attr('href', topHref).children('Back to top', Icon(h, ArrowUp)),
                                    ),
                            ),
                        }),
                    }),
                }),
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SitePage };
