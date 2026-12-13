import { Array, Data, Effect, Equal, Option, type Record, Ref, Schema, SchemaTransformation, Stream, Struct } from 'effect';
import { Command, Component, Mount } from 'effect/ui';
import { Portfolio } from '#/model/portfolio';
import { SiteState } from '#/site/state';

// --- [TYPES] ---------------------------------------------------------------------------

type Place = Data.TaggedEnum<{ Anchor: { readonly id: 'top' | 'work' }; Project: Position }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const silent = { scroll: 'manual', focusReset: 'manual' } as const satisfies NavigationInterceptOptions;
const instant = { behavior: 'instant' } as const satisfies ScrollIntoViewOptions;
const jump = Symbol('jump');

// --- [MODELS] --------------------------------------------------------------------------

class Position extends Schema.Opaque<Position>()(Schema.Struct({ project: Portfolio.Entry.fields.id, composition: Schema.optional(Portfolio.Composition.fields.id) }).pipe(Schema.fromURLSearchParams)) {}
const Anchor = Schema.TemplateLiteralParser(['entry-', Portfolio.Entry.fields.id]).pipe(Schema.decodeTo(Schema.toType(Portfolio.Entry.fields.id), SchemaTransformation.transform({ decode: ([, id]) => id, encode: (id) => ['entry-', id] as const })));
const decodePosition = Schema.decodeOption(Position);
const encodePosition = Schema.encodeOption(Position);
const decodeAnchor = Schema.decodeUnknownOption(Anchor);
const encodeAnchor = Schema.encodeSync(Anchor);
const decodeEditing = Schema.decodeOption(SiteState.Editing);
const Place = Data.taggedEnum<Place>();
const top = Place.Anchor({ id: 'top' });
const work = Place.Anchor({ id: 'work' });
const target = { project: Portfolio.Entry.fields.id, composition: Schema.optional(Portfolio.Composition.fields.id) };
const Action = Schema.TaggedUnion({ Jump: target, Select: target, Rest: { ...target, project: Schema.Option(Portfolio.Entry.fields.id) } });
const Event = Schema.TaggedUnion({ EditRequested: {}, HashChanged: { ...target, project: Schema.NullOr(Portfolio.Entry.fields.id) } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const href = Place.$match({
    Anchor: ({ id }) => `#${id}`,
    Project: ({ project, composition }) => encodePosition({ project, composition }).pipe(Option.match({ onNone: () => `#${work.id}`, onSome: (params) => `#${params}` })),
});

const read = (hash: string): Option.Option<Place> => {
    const text = hash.slice(1) || top.id;
    return Array.findFirst([top, work], ({ id }) => id === text).pipe(
        Option.orElse(() => Option.map(decodePosition(new URLSearchParams(text)), Place.Project)),
        Option.orElse(() => Option.map(decodeAnchor(text), (id) => Place.Project({ project: id }))),
    );
};

const project = (place: Option.Option<Place>) => place.pipe(Option.filter(Place.$is('Project')), Option.map(Struct.get('project')));

const chapterOf = (root: Element, id: (typeof Portfolio.Entry)['Type']['id']) => Option.fromNullOr(root.ownerDocument.getElementById(encodeAnchor(id)));

const visit = (place: Place, mode: NavigationHistoryBehavior): void => {
    const destination = href(place);
    history.scrollRestoration = Place.$is('Project')(place) ? 'manual' : 'auto';
    if (location.hash !== destination) {
        navigation.navigate(destination, { history: mode, info: silent });
    }
};

const land = (root: HTMLElement, from: Option.Option<Place>): void => {
    const destination = read(location.hash);
    const arrived = project(destination);
    arrived.pipe(
        Option.flatMap((id) => chapterOf(root, id)),
        Option.match({
            onNone: (): void => {
                if (!Option.exists(destination, Place.$is('Anchor'))) {
                    visit(work, 'replace');
                    root.querySelector<HTMLElement>(`#${work.id}`)?.scrollIntoView(instant);
                }
            },
            onSome: (chapter): void => {
                history.scrollRestoration = 'manual';
                if (!Equal.equals(arrived, project(from))) {
                    chapter.scrollIntoView(instant);
                }
            },
        }),
    );
};

const Mounted = Mount.makeStream('SiteNavigation', { args: { entryIds: Schema.Array(Portfolio.Entry.fields.id) } }, (root: HTMLDivElement, initial, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const signal = yield* Effect.abortSignal;
            const latest = yield* Ref.make(initial);
            navigation.addEventListener(
                'navigate',
                (event) => {
                    const landing =
                        event.info === jump || event.sourceElement !== null
                            ? Option.getOrUndefined(
                                  read(new URL(event.destination.url).hash).pipe(
                                      project,
                                      Option.flatMap((id) => chapterOf(root, id)),
                                  ),
                              )
                            : undefined;
                    if (event.canIntercept && (event.info === silent || landing !== undefined)) {
                        event.intercept(silent);
                    }
                    if (landing !== undefined) {
                        history.scrollRestoration = 'manual';
                        landing.querySelector<HTMLElement>('.chapter-title')?.focus({ preventScroll: true });
                        landing.scrollIntoView();
                    }
                    if (landing === undefined && event.info !== silent && event.hashChange) {
                        navigation.addEventListener('currententrychange', ({ from }) => land(root, read(new URL(from.url ?? location.href).hash)), { once: true, signal });
                    }
                },
                { signal },
            );
            yield* Effect.sync(() => land(root, Option.none()));
            yield* changes.pipe(
                Stream.runForEach((next) => Ref.set(latest, next)),
                Effect.forkScoped,
            );
            const changed = () =>
                read(location.hash).pipe(
                    Option.filter(Place.$is('Project')),
                    Option.filter(({ project: id }) => Ref.getUnsafe(latest).entryIds.includes(id)),
                    Option.match({
                        onNone: () => Event.cases.HashChanged.make({ project: null }),
                        onSome: ({ project: id, composition }) => Event.cases.HashChanged.make({ project: id, composition }),
                    }),
                );
            return decodeEditing(new URLSearchParams(location.search)).pipe(Option.as(Event.cases.EditRequested.make({})), Option.toArray, Stream.fromIterable, Stream.concat(Stream.fromEventListener(navigation, 'currententrychange').pipe(Stream.map(changed), Stream.prepend([changed()]))));
        }),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const SiteNavigation = Object.assign(Mounted, {
    Anchor,
    Event,
    Visit: Command.make('SiteNavigation.Visit', { args: { action: Action } }, ({ action }) =>
        Effect.sync(() =>
            Action.match(action, {
                Jump: ({ project: id, composition }) => {
                    navigation.navigate(href(Place.Project({ project: id, composition })), { info: jump });
                },
                Select: ({ project: id, composition }) => visit(Place.Project({ project: id, composition }), 'push'),
                Rest: ({ project: id, composition }) =>
                    visit(
                        Option.match(id, {
                            onNone: () => (Option.exists(Option.fromNullOr(document.getElementById(work.id)), (section) => section.getBoundingClientRect().top > (Number.parseFloat(getComputedStyle(document.documentElement).scrollPaddingTop) || 0)) ? top : work),
                            onSome: (rested) => Place.Project({ project: rested, composition }),
                        }),
                        'replace',
                    ),
            }),
        ).pipe(Effect.as(Component.noop)),
    ),
    shownComposition: (entry: (typeof Portfolio.Entry)['Type'], selections: Record.ReadonlyRecord<(typeof Portfolio.Entry)['Type']['id'], (typeof Portfolio.Composition)['Type']['id']>) =>
        Array.findFirst(entry.compositions, ({ id }) => id === selections[entry.id]).pipe(
            Option.orElse(() => Array.head(entry.compositions)),
            Option.map(Struct.get('id')),
        ),
    topHref: href(top),
    workAnchor: { id: work.id, href: href(work) } as const,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SiteNavigation };
