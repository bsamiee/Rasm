import { Array, Data, Effect, Equal, Equivalence, Option, Queue, Ref, Schema, Stream, Struct } from 'effect';
import { Command, Component, Mount } from 'effect/ui';
import { Composition, Entry } from '#/model/portfolio';
import { SiteState } from '#/site/state';

// --- [TYPES] ---------------------------------------------------------------------------

type Place = Data.TaggedEnum<{ Anchor: { readonly id: 'top' | 'work' }; Project: Position }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const silent = { scroll: 'manual', focusReset: 'manual' } as const satisfies NavigationInterceptOptions;
const instant = { behavior: 'instant' } as const satisfies ScrollIntoViewOptions;
const jump = Symbol('jump');

// --- [MODELS] --------------------------------------------------------------------------

class Position extends Schema.Opaque<Position>()(Schema.Struct({ project: Entry.fields.id, composition: Schema.optional(Composition.fields.id) }).pipe(Schema.fromURLSearchParams)) {}
const Place = Data.taggedEnum<Place>();
const top = Place.Anchor({ id: 'top' });
const work = Place.Anchor({ id: 'work' });
const target = { project: Entry.fields.id, composition: Schema.optional(Composition.fields.id) };
const Action = Schema.TaggedUnion({ Jump: target, Select: target });
const Event = Schema.TaggedUnion({ EditRequested: {}, HashChanged: { ...target, project: Schema.NullOr(Entry.fields.id) } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const href = Place.$match({
    Anchor: ({ id }) => `#${id}`,
    Project: ({ project, composition }) => Schema.encodeOption(Position)({ project, composition }).pipe(Option.match({ onNone: () => `#${work.id}`, onSome: (params) => `#${params}` })),
});

const read = (hash: string): Option.Option<Place> => {
    const text = hash.slice(1) || top.id;
    return Array.findFirst([top, work], ({ id }) => id === text).pipe(Option.orElse(() => Option.map(Schema.decodeOption(Position)(new URLSearchParams(text)), Place.Project)));
};

const project = (place: Option.Option<Place>) => place.pipe(Option.filter(Place.$is('Project')), Option.map(Struct.get('project')));

const chapterOf = (root: ParentNode, id: Entry['id']) => Option.fromNullOr(root.querySelector<HTMLElement>(`[data-chapter-id="${CSS.escape(id)}"]`));

const visit = (place: Place, mode: NavigationHistoryBehavior) => {
    const destination = href(place);
    history.scrollRestoration = Place.$is('Project')(place) ? 'manual' : 'auto';
    if (location.hash !== destination) {
        navigation.navigate(destination, { history: mode, info: silent });
    }
};

const line = () => Number.parseFloat(getComputedStyle(document.documentElement).scrollPaddingTop) || 0;

const shownComposition = (entry: Entry, selections: Readonly<Record<Entry['id'], Composition['id']>>) =>
    Array.findFirst(entry.compositions, ({ id }) => id === selections[entry.id]).pipe(
        Option.orElse(() => Array.head(entry.compositions)),
        Option.map(Struct.get('id')),
    );

const settle = (root: HTMLElement, from: Option.Option<Place>) => {
    const destination = read(location.hash);
    const arrived = project(destination);
    arrived.pipe(
        Option.flatMap((id) => chapterOf(root, id)),
        Option.match({
            onSome: (chapter) => {
                history.scrollRestoration = 'manual';
                if (!Equal.equals(arrived, project(from))) {
                    chapter.scrollIntoView(instant);
                }
            },
            onNone: () => {
                if (!Option.exists(destination, Place.$is('Anchor'))) {
                    visit(work, 'replace');
                    root.querySelector<HTMLElement>(`#${work.id}`)?.scrollIntoView(instant);
                }
            },
        }),
    );
};

const observed = <O extends ResizeObserver | IntersectionObserver, A>(make: (offer: (records: A) => void) => O, targets: readonly Element[]) =>
    Stream.callback<A>((queue) =>
        Effect.acquireRelease(
            Effect.sync(() => {
                const observer = make((records) => {
                    Queue.offerUnsafe(queue, records);
                });
                targets.forEach((node) => observer.observe(node));
                return observer;
            }),
            (observer) => Effect.sync(() => observer.disconnect()),
        ),
    );

const Visit = Command.make('SiteNavigation.Visit', { args: { action: Action } }, ({ action }) =>
    Effect.sync(() =>
        Action.match(action, {
            Jump: ({ project: id, composition }) => {
                navigation.navigate(href(Place.Project({ project: id, composition })), { info: jump });
            },
            Select: ({ project: id, composition }) => visit(Place.Project({ project: id, composition }), 'push'),
        }),
    ).pipe(Effect.as(Component.noop)),
);

const Mounted = Mount.makeStream('SiteNavigation', { args: { entryIds: Schema.Array(Entry.fields.id), editorOpen: Schema.Boolean, selections: Schema.Record(Entry.fields.id, Composition.fields.id) } }, (root: HTMLDivElement, initial, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const signal = yield* Effect.abortSignal;
            const latest = yield* Ref.make(initial);
            const settleInitial = yield* Effect.cached(Effect.sync(() => settle(root, Option.none())));
            navigation.addEventListener(
                'navigate',
                (event) => {
                    const landing =
                        event.info === jump || event.sourceElement !== null
                            ? read(new URL(event.destination.url).hash).pipe(
                                  project,
                                  Option.flatMap((id) => chapterOf(root, id)),
                              )
                            : Option.none();
                    if (event.canIntercept && (event.info === silent || Option.isSome(landing))) {
                        event.intercept(silent);
                    }
                    Option.match(landing, {
                        onNone: () => {
                            if (event.info !== silent && event.hashChange) {
                                navigation.addEventListener('currententrychange', ({ from }) => settle(root, read(new URL(from.url ?? location.href).hash)), { once: true, signal });
                            }
                        },
                        onSome: (chapter) => {
                            history.scrollRestoration = 'manual';
                            chapter.querySelector<HTMLElement>('.chapter-title')?.focus({ preventScroll: true });
                            chapter.scrollIntoView();
                        },
                    });
                },
                { signal },
            );
            yield* changes.pipe(
                Stream.tap((next) => Ref.set(latest, next)),
                Stream.changesWith(Equivalence.mapInput(Array.makeEquivalence(Equivalence.String), (args: typeof initial) => args.entryIds)),
                Stream.merge(Stream.fromEventListener(globalThis, 'resize')),
                Stream.merge(Option.fromNullOr(root.querySelector<HTMLElement>('.sticky-bar')).pipe(Option.match({ onNone: () => Stream.empty, onSome: (bar) => observed((offer: ResizeObserverCallback) => new ResizeObserver(offer), [bar]) }))),
                Stream.switchMap(() =>
                    Option.all({ bar: Option.fromNullOr(root.querySelector<HTMLElement>('.sticky-bar')), section: Option.fromNullOr(root.querySelector<HTMLElement>(`#${work.id}`)) }).pipe(
                        Option.match({
                            onNone: () => Stream.empty,
                            onSome: ({ bar, section }) => {
                                document.documentElement.style.setProperty('--sticky-height', `${bar.getBoundingClientRect().height}px`);
                                const margin = line();
                                return observed(
                                    (offer: (records: readonly IntersectionObserverEntry[]) => void) => new IntersectionObserver(offer, { rootMargin: `${-margin}px 0px ${margin + 1 - globalThis.innerHeight}px 0px` }),
                                    [section, ...Array.getSomes(Ref.getUnsafe(latest).entryIds.map((id) => chapterOf(root, id)))],
                                ).pipe(
                                    Stream.mapAccum(
                                        () => Option.none<ReadonlySet<Element>>(),
                                        (previous, records) => {
                                            const held = records.reduce(
                                                (set, { target: node, isIntersecting }) => (isIntersecting ? set.union(new Set([node])) : set.difference(new Set([node]))),
                                                Option.getOrElse(previous, () => new Set<Element>()),
                                            );
                                            return [Option.some(held), [{ held, section, first: Option.isNone(previous) }]];
                                        },
                                    ),
                                );
                            },
                        }),
                    ),
                ),
                Stream.runForEach(({ held, section, first }) =>
                    first
                        ? settleInitial
                        : Effect.sync(() => {
                              const { entryIds, editorOpen, selections } = Ref.getUnsafe(latest);
                              const pinned =
                                  Math.ceil(globalThis.scrollY + globalThis.innerHeight) >= document.documentElement.scrollHeight &&
                                  read(location.hash).pipe(
                                      project,
                                      Option.flatMap((id) => chapterOf(root, id)),
                                      Option.exists((chapter) => chapter.getBoundingClientRect().top < globalThis.innerHeight),
                                  );
                              if (!editorOpen && !pinned) {
                                  visit(
                                      Array.findLast(entryIds, (id) => Option.exists(chapterOf(root, id), (chapter) => held.has(chapter))).pipe(
                                          Option.match({
                                              onNone: () => (section.getBoundingClientRect().top > line() ? top : work),
                                              onSome: (id) => Place.Project({ project: id, composition: selections[id] }),
                                          }),
                                      ),
                                      'replace',
                                  );
                              }
                          }),
                ),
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
            return Schema.decodeOption(SiteState.Editing)(new URLSearchParams(location.search)).pipe(Option.as(Event.cases.EditRequested.make({})), Option.toArray, Stream.fromIterable, Stream.concat(Stream.fromEventListener(navigation, 'currententrychange').pipe(Stream.map(changed), Stream.prepend([changed()]))));
        }),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const SiteNavigation = Object.assign(Mounted, {
    Event,
    Visit,
    shownComposition,
    topHref: href(top),
    workAnchor: { id: work.id, href: href(work) } as const,
    entryHref: (entry: Entry, selections: Readonly<Record<Entry['id'], Composition['id']>>) => href(Place.Project({ project: entry.id, composition: shownComposition(entry, selections).pipe(Option.getOrUndefined) })),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SiteNavigation };
