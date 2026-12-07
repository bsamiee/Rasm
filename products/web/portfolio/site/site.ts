import { Session } from '@rasm/web-hosting/auth/session';
import { Icon } from '@rasm/web-ui/icon';
import { Array, Option, Schema } from 'effect';
import { Component, Head, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlHead, HtmlSubscription } from 'effect/ui/html';
import { Button, Dialog, DialogTrigger } from 'effect/ui/kit';
import { ArrowDown, ArrowUp, Plus } from 'lucide';
import { Labels } from '#/media/labels';
import { MediaFigure } from '#/media/media-figure';
import { Bootstrap } from '#/model/api';
import { Composition } from '#/model/placement';
import { Entry, PortfolioData } from '#/model/portfolio';
import { Chapter } from '#/site/chapter';
import { SiteNavigation } from '#/site/navigation';
import { SiteState } from '#/site/state';
import { WorkIndex } from '#/site/work-index';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EDITOR_POPUP_ID = 'portfolio-editor';

// --- [MODELS] --------------------------------------------------------------------------

const OpenerRef = Html.ref('EditorOpener', 'button');

class SiteModel extends Schema.Opaque<SiteModel>()(
    Schema.Struct({
        editor: SiteState.EditorView,
        revised: Schema.NullOr(PortfolioData),
        preview: Schema.NullOr(PortfolioData),
        activeEntry: Schema.NullOr(Entry.fields.id),
        selections: Schema.Record(Entry.fields.id, Composition.fields.id),
        reducedMotion: Schema.Boolean,
        narrow: Schema.Boolean,
        navSeq: Schema.Int,
        navAction: Schema.NullOr(SiteNavigation.Action),
    }),
) {}

const SiteMessage = UiSchema.TaggedEnum({
    PublishedRevised: { published: PortfolioData },
    SetPreview: { preview: Schema.NullOr(PortfolioData) },
    ClosedEditor: {},
    OpenedEditor: {},
    RequestedEdit: {},
    ChangedReducedMotion: { reduced: Schema.Boolean },
    ChangedNarrow: { narrow: Schema.Boolean },
    ReceivedNavigation: { event: SiteNavigation.Event },
    JumpedToEntry: { project: Entry.fields.id },
    SelectedComposition: { project: Entry.fields.id, composition: Schema.optional(Composition.fields.id) },
    ReturnedToPublished: {},
    ContinuedEditing: {},
    CompletedFocus: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const activeDocument = (model: SiteModel, props: Bootstrap) => model.preview ?? model.revised ?? props.published;

const LazyEditor = Component.lazy('Editor', () => import('#/editor/editor').then((module) => module.Editor));

const renderSessionControls = (h: Html.H<typeof SiteMessage.Type>, session: Bootstrap['session'], model: SiteModel) => {
    if (session === 'allowed') {
        return [
            DialogTrigger(h, {
                element: h.button.ref(OpenerRef).class('quiet-link'),
                props: { open: model.editor === 'open', popupId: EDITOR_POPUP_ID },
                onPress: model.editor === 'open' ? SiteMessage.ClosedEditor() : SiteMessage.OpenedEditor(),
            }).children('Edit portfolio'),
            model.editor === 'idle'
                ? undefined
                : LazyEditor(h, {
                      key: 'portfolio-editor',
                      props: { open: model.editor === 'open', popupId: EDITOR_POPUP_ID },
                      fallback: (result) =>
                          result._tag === 'Failure'
                              ? Dialog(h, {
                                    key: 'editor-error-dialog',
                                    props: { open: model.editor === 'open' },
                                    onEmit: {
                                        RequestedOpen: () => SiteMessage.OpenedEditor(),
                                        RequestedClose: () => SiteMessage.ClosedEditor(),
                                        Settled: () => undefined,
                                    },
                                    view: (dialog) =>
                                        h.div.children(
                                            dialog
                                                .portal(h.div)
                                                ?.children(
                                                    dialog.backdrop(h.div.class('modal-backdrop')),
                                                    dialog
                                                        .viewport(h.div.class('modal-viewport'))
                                                        .children(dialog.popup(h.div.class('notice')).children(dialog.title(h.h2).children('Editor failed to open'), h.p.class('hint').children('Published portfolio is unaffected'), dialog.close(h.button.class('button')).children('Close'))),
                                                ),
                                        ),
                                })
                              : h.output.class('notice').children('Opening editor…'),
                  }),
        ];
    }
    if (session === 'signedIn') {
        return h.a.class('quiet-link').attrs({ href: Session.paths.signOut, target: '_top' }).children('Sign out');
    }
    return h.a
        .class('quiet-link')
        .attrs({ href: Session.signIn(`/?${new URLSearchParams({ [SiteState.edit.name]: SiteState.edit.value }).toString()}`), target: '_top' })
        .children('Owner sign-in');
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Site = Html.component({
    name: 'Site',
    props: Bootstrap,
    model: SiteModel,
    message: SiteMessage,
}).make({
    init: () => ({
        editor: 'idle' as const,
        revised: null,
        preview: null,
        activeEntry: null,
        selections: {},
        reducedMotion: false,
        narrow: false,
        navSeq: 0,
        navAction: null,
    }),
    head: ({ model, props }) => {
        const { portfolio } = activeDocument(model, props);
        return [Head.title(Labels.joinDetails([portfolio.name ?? 'Portfolio', 'Architecture'])), HtmlHead.meta({ name: 'description', content: portfolio.introduction ?? 'Selected architectural projects and studies' })];
    },
    subscriptions: () => [HtmlSubscription.onMediaQuery('(prefers-reduced-motion: reduce)', (reduced) => SiteMessage.ChangedReducedMotion({ reduced })), HtmlSubscription.onMediaQuery('(width < 850px)', (narrow) => SiteMessage.ChangedNarrow({ narrow }))],
    update: {
        PublishedRevised: ($, { published }) => $.evolve({ revised: published, preview: null }),
        SetPreview: ($, { preview }) => $.evolve({ preview }),
        ClosedEditor: ($) => $.evolve({ editor: 'closed' as const }),
        OpenedEditor: ($) => $.evolve({ editor: 'open' as const }),
        RequestedEdit: ($) => ($.props.session === 'allowed' ? $.evolve({ editor: 'open' as const }).run(HtmlCommand.focus(OpenerRef, () => SiteMessage.CompletedFocus(), { preventScroll: true })) : $.model),
        ChangedReducedMotion: ($, { reduced }) => $.evolve({ reducedMotion: reduced }),
        ChangedNarrow: ($, { narrow }) => $.evolve({ narrow }),
        ReceivedNavigation: ($, { event }) =>
            SiteNavigation.Event.match(event, {
                EditRequested: () => ($.props.session === 'allowed' ? $.evolve({ editor: 'open' as const }).run(HtmlCommand.focus(OpenerRef, () => SiteMessage.CompletedFocus(), { preventScroll: true })) : $.model),
                HashChanged: ({ project, composition }) =>
                    $.evolve({
                        activeEntry: project,
                        ...(project !== null && composition !== undefined ? { selections: { ...$.model.selections, [project]: composition } } : {}),
                    }),
            }),
        JumpedToEntry: ($, { project }) => {
            const { portfolio } = activeDocument($.model, $.props);
            const entry = Array.findFirst(portfolio.entries, ({ id }) => id === project).pipe(Option.getOrUndefined);
            const composition = Option.getOrUndefined(SiteNavigation.shownComposition(entry, $.model.selections[project]));
            return $.evolve({
                activeEntry: project,
                ...(composition === undefined ? {} : { selections: { ...$.model.selections, [project]: composition } }),
                navSeq: $.model.navSeq + 1,
                navAction: { _tag: 'JumpToEntry' as const, project, ...(composition === undefined ? {} : { composition }) },
            });
        },
        SelectedComposition: ($, { project, composition }) =>
            $.evolve({
                activeEntry: project,
                ...(composition === undefined ? {} : { selections: { ...$.model.selections, [project]: composition } }),
                navSeq: $.model.navSeq + 1,
                navAction: { _tag: 'SelectComposition' as const, project, ...(composition === undefined ? {} : { composition }) },
            }),
        ReturnedToPublished: ($) => $.evolve({ preview: null }),
        ContinuedEditing: ($) => $.evolve({ editor: 'open' as const }).run(HtmlCommand.focus(OpenerRef, () => SiteMessage.CompletedFocus(), { preventScroll: true })),
        CompletedFocus: ($) => $.model,
    },
    view: (h, model) => {
        const { session } = h.props;
        const { portfolio } = activeDocument(model, h.props);
        const populated = portfolio.entries.length > 0;
        const entryIds = portfolio.entries.map(({ id }) => id);
        return SiteState.Provider(h, {
            key: 'site-provider',
            props: {
                published: model.revised ?? h.props.published,
                session,
                reducedMotion: model.reducedMotion,
            },
            onEmit: {
                PublishedRevised: ({ published }) => SiteMessage.PublishedRevised({ published }),
                SetPreview: ({ preview }) => SiteMessage.SetPreview({ preview }),
                ClosedEditor: () => SiteMessage.ClosedEditor(),
            },
            view: () =>
                h.div
                    .class('site-root')
                    .onMount(
                        SiteNavigation({
                            entryIds,
                            editorOpen: model.editor === 'open',
                            selections: model.selections,
                            navSeq: model.navSeq,
                            navAction: model.navAction,
                        }).pipe(Mount.map((event) => SiteMessage.ReceivedNavigation({ event }))),
                    )
                    .children(
                        h.a.class('skip-link').attr('href', SiteNavigation.workAnchor.href).children('Skip to work'),
                        h.header.class('site-header').children(
                            h.a
                                .class('site-name')
                                .attr('href', SiteNavigation.topHref)
                                .children(portfolio.name ?? 'Portfolio', Icon.lucide(h, Plus, { size: 36, strokeWidth: 2, attrs: { 'vector-effect': 'non-scaling-stroke' } })),
                            renderSessionControls(h, session, model),
                        ),
                        model.narrow
                            ? undefined
                            : WorkIndex(h, {
                                  entries: portfolio.entries,
                                  active: model.activeEntry,
                                  onJump: ({ id }) => SiteMessage.JumpedToEntry({ project: id }),
                              }),
                        WorkIndex.StickyBar(h, {
                            entries: portfolio.entries,
                            active: model.activeEntry,
                            compact: model.narrow,
                            onJump: ({ id }) => SiteMessage.JumpedToEntry({ project: id }),
                            children:
                                model.preview === null
                                    ? undefined
                                    : h.div
                                          .class('preview-bar')
                                          .children(
                                              h.span('Private preview · snapshot'),
                                              Button(h, { onPress: SiteMessage.ContinuedEditing() }).class('button', 'button-outline').children('Continue editing'),
                                              Button(h, { onPress: SiteMessage.ReturnedToPublished() }).class('button', 'button-ghost').children('Return to published'),
                                          ),
                        }),
                        h.div.class('site-content').children(
                            h.main(
                                h.section.class('site-introduction').children(
                                    h.div.class('introduction-text').children(
                                        h.h1.class('site-title').children('Selected', h.br, h.span('work', h.span.class('accent').children('.'))),
                                        h.div(
                                            h.p.class('lead').children(portfolio.introduction ?? ''),
                                            populated
                                                ? h.a
                                                      .class('plain-link')
                                                      .attr('href', SiteNavigation.workAnchor.href)
                                                      .children('View work', Icon.lucide(h, ArrowDown, { size: 12, strokeWidth: 1.5 }))
                                                : undefined,
                                        ),
                                    ),
                                    portfolio.hero === undefined
                                        ? h.div.class('hero-placeholder').children(h.span.class('eyebrow').children('Hero placement'), Icon.lucide(h, Plus, { size: 44, strokeWidth: 1, attrs: { 'vector-effect': 'non-scaling-stroke' } }))
                                        : h.div.class('hero-media').children(
                                              MediaFigure(h, {
                                                  key: `hero-${portfolio.hero.asset.id}`,
                                                  props: { active: true, placement: portfolio.hero, presentation: 'expandable', priority: true, renderMedia: true },
                                              }),
                                          ),
                                ),
                                h.section
                                    .class('site-work')
                                    .attrs({ 'data-populated': `${populated}`, id: SiteNavigation.workAnchor.id, tabindex: '-1' })
                                    .children(
                                        h.div(h.h2.class('work-title').children('Projects and studies')),
                                        portfolio.entries.map((entry) =>
                                            Chapter(h, {
                                                key: entry.id,
                                                props: {
                                                    entry,
                                                    selected: model.selections[entry.id],
                                                    reducedMotion: model.reducedMotion,
                                                },
                                                onEmit: {
                                                    SelectedComposition: ({ project, composition }) => SiteMessage.SelectedComposition({ project, ...(composition === undefined ? {} : { composition }) }),
                                                },
                                            }),
                                        ),
                                        populated ? undefined : h.div.class('work-empty').children(h.h3('No work published yet')),
                                    ),
                            ),
                            h.footer.class('site-footer').children(
                                h.span(portfolio.name ?? ''),
                                portfolio.email === undefined ? undefined : h.a.class('plain-link').attr('href', `mailto:${portfolio.email}`).children('Contact'),
                                h.a
                                    .class('plain-link')
                                    .attr('href', SiteNavigation.topHref)
                                    .children('Back to top', Icon.lucide(h, ArrowUp, { size: 20, strokeWidth: 1.5 })),
                            ),
                        ),
                    ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Site };
