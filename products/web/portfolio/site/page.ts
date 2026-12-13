import { Session } from '@rasm/web-hosting/auth/session';
import { Icon } from '@rasm/web-ui/display/icon';
import { AppShell } from '@rasm/web-ui/navigation/app-shell';
import { SkipLink } from '@rasm/web-ui/navigation/skip-link';
import { OverlayDialog } from '@rasm/web-ui/overlay/dialog';
import { Option, Schema } from 'effect';
import { Command, Component, Head, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlHead, HtmlSubscription } from 'effect/ui/html';
import { Button, DialogTrigger } from 'effect/ui/kit';
import { ArrowDown, ArrowUp, Plus } from 'lucide';
import { MediaFigure } from '#/media/figure';
import { Labels } from '#/model/labels';
import { Portfolio } from '#/model/portfolio';
import { Chapter } from '#/site/chapter';
import { SiteNavigation } from '#/site/navigation';
import { SiteState } from '#/site/state';
import { WorkIndex } from '#/site/work-index';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EDITOR_POPUP_ID = 'portfolio-editor';

// --- [MODELS] --------------------------------------------------------------------------

const OpenerRef = Html.ref('EditorOpener', 'button');
const focusOpener = HtmlCommand.Focus.make({ ref: OpenerRef, options: { preventScroll: true } }).pipe(Command.asNoop);

class SiteModel extends Schema.Opaque<SiteModel>()(
    Schema.Struct({
        editor: SiteState.DialogPhase,
        revised: Schema.NullOr(Portfolio.Data),
        preview: Schema.NullOr(Portfolio.Data),
        activeEntry: Schema.NullOr(Portfolio.Entry.fields.id),
        selections: Schema.Record(Portfolio.Entry.fields.id, Portfolio.Composition.fields.id),
        reducedMotion: Schema.Boolean,
    }),
) {}

const SiteMessage = UiSchema.TaggedEnum({
    PublishedRevised: { published: Portfolio.Data },
    SetPreview: { preview: Schema.NullOr(Portfolio.Data) },
    ClosedEditor: {},
    OpenedEditor: {},
    ChangedReducedMotion: { reduced: Schema.Boolean },
    ReceivedNavigation: { event: SiteNavigation.Event },
    JumpedToEntry: { project: Portfolio.Entry.fields.id, composition: Schema.optional(Portfolio.Composition.fields.id) },
    SelectedComposition: { project: Portfolio.Entry.fields.id, composition: Schema.optional(Portfolio.Composition.fields.id) },
    RestedEntry: { project: Schema.Option(Portfolio.Entry.fields.id) },
    ReturnedToPublished: {},
    ContinuedEditing: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const activeDocument = (model: SiteModel, props: typeof SiteState.Bootstrap.Type) => model.preview ?? model.revised ?? props.published;

const LazyEditor = Component.lazy('EditorPanel', () => import('#/editor/panel').then((module) => module.EditorPanel));

const LazyAppearanceChoice = Component.lazy('AppearanceChoice', () => import('#/site/appearance-choice').then((module) => module.AppearanceChoice));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Site = Html.component({
    name: 'Site',
    props: SiteState.Bootstrap,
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
    }),
    head: ({ model, props }) => {
        const { portfolio } = activeDocument(model, props);
        return [Head.title(Labels.joinDetails([portfolio.name ?? Labels.siteName, 'Architecture'])), HtmlHead.meta({ name: 'description', content: portfolio.introduction ?? 'Selected architectural projects and studies' })];
    },
    subscriptions: () => [HtmlSubscription.onMediaQuery('(prefers-reduced-motion: reduce)', (reduced) => SiteMessage.ChangedReducedMotion({ reduced }))],
    update: {
        PublishedRevised: ($, { published }) => $.evolve({ revised: published, preview: null }),
        SetPreview: ($, { preview }) => $.evolve({ preview }),
        ClosedEditor: ($) => $.evolve({ editor: 'closed' as const }),
        OpenedEditor: ($) => $.evolve({ editor: 'open' as const }),
        ChangedReducedMotion: ($, { reduced }) => $.evolve({ reducedMotion: reduced }),
        ReceivedNavigation: ($, { event }) =>
            SiteNavigation.Event.match(event, {
                EditRequested: () => ($.props.session === 'allowed' ? $.evolve({ editor: 'open' as const }).run(focusOpener) : $.model),
                HashChanged: ({ project, composition }) =>
                    $.evolve({
                        activeEntry: project,
                        ...(project !== null && composition !== undefined ? { selections: { ...$.model.selections, [project]: composition } } : {}),
                    }),
            }),
        JumpedToEntry: ($, { project, composition }) => $.run(SiteNavigation.Visit.make({ action: { _tag: 'Jump', project, composition } })),
        SelectedComposition: ($, { project, composition }) =>
            $.evolve({
                activeEntry: project,
                ...(composition === undefined ? {} : { selections: { ...$.model.selections, [project]: composition } }),
            }).run(SiteNavigation.Visit.make({ action: { _tag: 'Select', project, composition } })),
        RestedEntry: ($, { project }) =>
            $.model.editor === 'open'
                ? $.model
                : $.run(
                      SiteNavigation.Visit.make({
                          action: {
                              _tag: 'Rest',
                              project,
                              composition: project.pipe(
                                  Option.flatMapNullishOr((id) => $.model.selections[id]),
                                  Option.getOrUndefined,
                              ),
                          },
                      }),
                  ),
        ReturnedToPublished: ($) => $.evolve({ preview: null }),
        ContinuedEditing: ($) => $.evolve({ editor: 'open' as const }).run(focusOpener),
    },
    view: (h, model) => {
        const { session } = h.props;
        const { portfolio } = activeDocument(model, h.props);
        const populated = portfolio.entries.length > 0;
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
                h.div.onMount(SiteNavigation({ entryIds: portfolio.entries.map(({ id }) => id) }).pipe(Mount.map((event) => SiteMessage.ReceivedNavigation({ event })))).children(
                    SkipLink(h, { key: 'skip', props: { target: SiteNavigation.workAnchor.id } }),
                    h.header
                        .class('site-header')
                        .attr('data-row', 'between')
                        .children(
                            h.a
                                .class('site-name')
                                .attrs({ 'data-row': '', href: SiteNavigation.topHref })
                                .children(portfolio.name ?? Labels.siteName, Icon(h, { key: 'mark', props: { icon: Plus } })),
                            (
                                {
                                    allowed: () => [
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
                                                          ? OverlayDialog(h, {
                                                                key: 'editor-error-dialog',
                                                                props: { open: model.editor === 'open', id: EDITOR_POPUP_ID, title: 'Editor failed to open', description: 'Published portfolio is unaffected' },
                                                                onEmit: { RequestedClose: () => SiteMessage.ClosedEditor(), Settled: () => undefined },
                                                            })
                                                          : h.output.class('chapter-empty').attr('data-surface', 'canvas').children('Opening editor…'),
                                              }),
                                    ],
                                    signedIn: () => h.a.class('quiet-link').attrs({ href: Session.paths.signOut, target: '_top' }).children('Sign out'),
                                    signedOut: () =>
                                        h.a
                                            .class('quiet-link')
                                            .attrs({ href: Session.signIn(`/?${new URLSearchParams({ edit: 'true' } satisfies typeof SiteState.Editing.Type)}`), target: '_top' })
                                            .children('Owner sign-in'),
                                } as const
                            )[session](),
                        ),
                    h.div
                        .class('sticky-bar')
                        .onMount(AppShell.sticky({ property: '--sticky-height' }))
                        .children(
                            model.preview === null
                                ? undefined
                                : h.div
                                      .class('preview-bar', 'caption')
                                      .attrs({ 'data-row': '', 'data-surface': 'inverse' })
                                      .children(
                                          h.span('Private draft preview'),
                                          Button(h, { onPress: SiteMessage.ContinuedEditing() }).class('button', 'button-outline').children('Continue editing'),
                                          Button(h, { onPress: SiteMessage.ReturnedToPublished() }).class('button', 'button-ghost').children('Return to published'),
                                      ),
                            WorkIndex(h, {
                                entries: portfolio.entries,
                                active: model.activeEntry,
                                onJump: (entry) => SiteMessage.JumpedToEntry({ project: entry.id, composition: SiteNavigation.shownComposition(entry, model.selections).pipe(Option.getOrUndefined) }),
                                onRested: (project) => SiteMessage.RestedEntry({ project }),
                            }),
                        ),
                    h.div.class('site-content').children(
                        h.main(
                            h.section.class('site-introduction').children(
                                h.div.class('introduction-text').children(
                                    h.h1.class('site-title').children('Selected', h.br, h.span('work', h.span.class('accent').children('.'))),
                                    h.div.attr('data-stack', '').children(
                                        portfolio.introduction === undefined ? undefined : h.p.class('lead').children(portfolio.introduction),
                                        populated
                                            ? h.a
                                                  .class('plain-link', 'caption')
                                                  .attr('href', SiteNavigation.workAnchor.href)
                                                  .children('View work', Icon(h, { key: 'work', props: { icon: ArrowDown } }))
                                            : undefined,
                                    ),
                                ),
                                portfolio.hero === undefined
                                    ? h.div
                                          .class('hero-placeholder')
                                          .attrs({ 'data-center': '', 'data-surface': 'panel' })
                                          .children(h.span.class('eyebrow', 'meta').children('Hero placement'), Icon(h, { key: 'hero', props: { icon: Plus } }))
                                    : h.div
                                          .class('hero-media')
                                          .attr('data-center', '')
                                          .children(
                                              MediaFigure(h, {
                                                  key: `hero-${portfolio.hero.asset.id}`,
                                                  props: { active: true, placement: portfolio.hero, presentation: 'expandable', priority: true, renderMedia: true },
                                              }),
                                          ),
                            ),
                            h.section
                                .class('site-work')
                                .attrs({ 'data-populated': populated ? '' : undefined, id: SiteNavigation.workAnchor.id, tabindex: '-1' })
                                .children(
                                    h.div(h.h2.class(populated ? 'caption' : 'work-title').children('Projects and studies')),
                                    portfolio.entries.map((entry) =>
                                        Chapter(h, {
                                            key: entry.id,
                                            props: {
                                                entry,
                                                selected: model.selections[entry.id],
                                            },
                                            onEmit: {
                                                SelectedComposition: ({ project, composition }) => SiteMessage.SelectedComposition({ project, composition }),
                                            },
                                        }),
                                    ),
                                    populated ? undefined : h.div.class('work-empty').children(h.h3('No work published yet')),
                                ),
                        ),
                        h.footer
                            .class('site-footer', 'caption')
                            .attr('data-row', 'between')
                            .children(
                                portfolio.name === undefined ? undefined : h.span(portfolio.name),
                                portfolio.email === undefined ? undefined : h.a.class('plain-link').attr('href', `mailto:${portfolio.email}`).children('Contact'),
                                LazyAppearanceChoice(h, { key: 'appearance' }),
                                h.a
                                    .class('plain-link')
                                    .attr('href', SiteNavigation.topHref)
                                    .children('Back to top', Icon(h, { key: 'top', props: { icon: ArrowUp } })),
                            ),
                    ),
                ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Site };
