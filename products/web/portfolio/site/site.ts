import { Session } from '@rasm/web-hosting/auth/session';
import { Appearance } from '@rasm/web-ui/appearance';
import { Icon } from '@rasm/web-ui/display/icon';
import { Choice } from '@rasm/web-ui/form/choice';
import { SkipLink } from '@rasm/web-ui/navigation/skip-link';
import { Array, Match, Option, Schema } from 'effect';
import { Command, Component, Head, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlHead, HtmlSubscription } from 'effect/ui/html';
import { Button, Dialog, DialogTrigger } from 'effect/ui/kit';
import { ArrowDown, ArrowUp, Plus } from 'lucide';
import { Labels } from '#/media/labels';
import { MediaFigure } from '#/media/media-figure';
import { Composition, Entry, PortfolioData } from '#/model/portfolio';
import { Chapter } from '#/site/chapter';
import { SiteNavigation } from '#/site/navigation';
import { SiteState } from '#/site/state';
import { WorkIndex } from '#/site/work-index';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EDITOR_POPUP_ID = 'portfolio-editor';
const APPEARANCES = { light: 'Light', dark: 'Dark', 'light dark': 'System' } as const satisfies Record<(typeof Appearance.Preference)['Type'], string>;

// --- [MODELS] --------------------------------------------------------------------------

const OpenerRef = Html.ref('EditorOpener', 'button');
const focusOpener = HtmlCommand.Focus.make({ ref: OpenerRef, options: { preventScroll: true } }).pipe(Command.asNoop);

class SiteModel extends Schema.Opaque<SiteModel>()(
    Schema.Struct({
        editor: SiteState.DialogPhase,
        revised: Schema.NullOr(PortfolioData),
        preview: Schema.NullOr(PortfolioData),
        activeEntry: Schema.NullOr(Entry.fields.id),
        selections: Schema.Record(Entry.fields.id, Composition.fields.id),
        reducedMotion: Schema.Boolean,
    }),
) {}

const SiteMessage = UiSchema.TaggedEnum({
    PublishedRevised: { published: PortfolioData },
    SetPreview: { preview: Schema.NullOr(PortfolioData) },
    ClosedEditor: {},
    OpenedEditor: {},
    ChangedReducedMotion: { reduced: Schema.Boolean },
    ReceivedNavigation: { event: SiteNavigation.Event },
    JumpedToEntry: { project: Entry.fields.id, composition: Schema.optional(Composition.fields.id) },
    SelectedComposition: { project: Entry.fields.id, composition: Schema.optional(Composition.fields.id) },
    SettledEntry: { project: Schema.Option(Entry.fields.id) },
    ReturnedToPublished: {},
    ContinuedEditing: {},
    ChangedAppearance: { preference: Appearance.Preference },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const activeDocument = (model: SiteModel, props: typeof SiteState.Bootstrap.Type) => model.preview ?? model.revised ?? props.published;

const LazyEditor = Component.lazy('Editor', () => import('#/editor/editor').then((module) => module.Editor));

const AppearanceChoice = Choice.of(Appearance.Preference);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Site = Html.component({
    name: 'Site',
    props: SiteState.Bootstrap,
    model: SiteModel,
    message: SiteMessage,
    reads: { appearance: Appearance.shared },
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
        return [Head.title(Labels.joinDetails([portfolio.name ?? 'Portfolio', 'Architecture'])), HtmlHead.meta({ name: 'description', content: portfolio.introduction ?? 'Selected architectural projects and studies' })];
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
        SettledEntry: ($, { project }) =>
            $.model.editor === 'open'
                ? $.model
                : $.run(
                      SiteNavigation.Visit.make({
                          action: {
                              _tag: 'Settle',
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
        ChangedAppearance: ($, { preference }) => $.run(Appearance.shared.set(preference)),
    },
    view: (h, model) => {
        const { session } = h.props;
        const { portfolio } = activeDocument(model, h.props);
        const populated = portfolio.entries.length > 0;
        return Appearance.Root(h, {
            slots: {
                content: SiteState.Provider(h, {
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
                            .onMount(SiteNavigation({ entryIds: portfolio.entries.map(({ id }) => id) }).pipe(Mount.map((event) => SiteMessage.ReceivedNavigation({ event }))))
                            .children(
                                SkipLink(h, { key: 'skip', props: { target: SiteNavigation.workAnchor.id } }),
                                h.header.class('site-header').children(
                                    h.a
                                        .class('site-name')
                                        .attr('href', SiteNavigation.topHref)
                                        .children(portfolio.name ?? 'Portfolio', Icon(h, { key: 'mark', props: { icon: Plus } })),
                                    Match.value(session).pipe(
                                        Match.when('allowed', () => [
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
                                                                                        .children(
                                                                                            dialog.popup(h.div.class('notice')).children(dialog.title(h.h2).children('Editor failed to open'), h.p.class('hint').children('Published portfolio is unaffected'), dialog.close(h.button.class('button')).children('Close')),
                                                                                        ),
                                                                                ),
                                                                        ),
                                                                })
                                                              : h.output.class('notice').children('Opening editor…'),
                                                  }),
                                        ]),
                                        Match.when('signedIn', () => h.a.class('quiet-link').attrs({ href: Session.paths.signOut, target: '_top' }).children('Sign out')),
                                        Match.when('signedOut', () =>
                                            h.a
                                                .class('quiet-link')
                                                .attrs({ href: Session.signIn(`/?${new URLSearchParams({ edit: 'true' } satisfies typeof SiteState.Editing.Type)}`), target: '_top' })
                                                .children('Owner sign-in'),
                                        ),
                                        Match.exhaustive,
                                    ),
                                ),
                                h.div.class('sticky-bar').children(
                                    model.preview === null
                                        ? undefined
                                        : h.div
                                              .class('preview-bar')
                                              .children(
                                                  h.span('Private preview · snapshot'),
                                                  Button(h, { onPress: SiteMessage.ContinuedEditing() }).class('button', 'button-outline').children('Continue editing'),
                                                  Button(h, { onPress: SiteMessage.ReturnedToPublished() }).class('button', 'button-ghost').children('Return to published'),
                                              ),
                                    WorkIndex(h, {
                                        entries: portfolio.entries,
                                        active: model.activeEntry,
                                        onJump: (entry) => SiteMessage.JumpedToEntry({ project: entry.id, composition: SiteNavigation.shownComposition(entry, model.selections).pipe(Option.getOrUndefined) }),
                                        onSettled: (project) => SiteMessage.SettledEntry({ project }),
                                    }),
                                ),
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
                                                              .children('View work', Icon(h, { key: 'work', props: { icon: ArrowDown } }))
                                                        : undefined,
                                                ),
                                            ),
                                            portfolio.hero === undefined
                                                ? h.div.class('hero-placeholder').children(h.span.class('eyebrow').children('Hero placement'), Icon(h, { key: 'hero', props: { icon: Plus } }))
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
                                                        },
                                                        onEmit: {
                                                            SelectedComposition: ({ project, composition }) => SiteMessage.SelectedComposition({ project, composition }),
                                                        },
                                                    }),
                                                ),
                                                populated ? undefined : h.div.class('work-empty').children(h.h3('No work published yet')),
                                            ),
                                    ),
                                    h.footer.class('site-footer').children(
                                        h.span(portfolio.name ?? ''),
                                        portfolio.email === undefined ? undefined : h.a.class('plain-link').attr('href', `mailto:${portfolio.email}`).children('Contact'),
                                        AppearanceChoice(h, { props: { label: 'Appearance', options: Array.map(Appearance.Preference.literals, (value) => ({ value, label: APPEARANCES[value] })), value: h.reads.appearance }, onEmit: { Changed: ({ value }) => SiteMessage.ChangedAppearance({ preference: value }) } }),
                                        h.a
                                            .class('plain-link')
                                            .attr('href', SiteNavigation.topHref)
                                            .children('Back to top', Icon(h, { key: 'top', props: { icon: ArrowUp } })),
                                    ),
                                ),
                            ),
                }),
            },
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Site };
