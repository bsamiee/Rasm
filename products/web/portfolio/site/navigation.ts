import { Array, type Cause, Data, Effect, Equal, Function, Option, Queue, Schema, Stream, Struct } from 'effect';
import { Mount } from 'effect/ui';
import { Composition } from '#/model/placement';
import { Entry } from '#/model/portfolio';
import { SiteState } from '#/site/state';

// --- [TYPES] ---------------------------------------------------------------------------

type Place = Data.TaggedEnum<{ Anchor: { readonly id: 'top' | 'work' }; Project: Position }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const silent = { scroll: 'manual', focusReset: 'manual' } as const satisfies NavigationInterceptOptions;
const instant = { behavior: 'instant' } as const satisfies ScrollIntoViewOptions;

// --- [MODELS] --------------------------------------------------------------------------

class Position extends Schema.Opaque<Position>()(Schema.Struct({ project: Entry.fields.id, composition: Schema.optional(Composition.fields.id) }).pipe(Schema.fromURLSearchParams)) {}
const Place = Data.taggedEnum<Place>();
const top = Place.Anchor({ id: 'top' });
const work = Place.Anchor({ id: 'work' });

const NavigationAction = Schema.TaggedUnion({
    JumpToEntry: { project: Entry.fields.id, composition: Schema.optional(Composition.fields.id) },
    SelectComposition: { project: Entry.fields.id, composition: Schema.optional(Composition.fields.id) },
});

const NavigationEvent = Schema.TaggedUnion({
    EditRequested: {},
    HashChanged: { project: Schema.NullOr(Entry.fields.id), composition: Schema.optional(Composition.fields.id) },
});

const navigationMountArgs = {
    entryIds: Schema.Array(Entry.fields.id),
    editorOpen: Schema.Boolean,
    selections: Schema.Record(Entry.fields.id, Composition.fields.id),
    navSeq: Schema.Int,
    navAction: Schema.NullOr(NavigationAction),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const href = Place.$match({
    Anchor: ({ id }) => `#${id}`,
    Project: ({ project, composition }) => Option.match(Schema.encodeOption(Position)({ project, composition }), { onNone: () => `#${work.id}`, onSome: (params) => `#${params}` }),
});

const read = (hash: string): Option.Option<Place> => {
    const text = hash.slice(1) || top.id;
    return Array.findFirst([top, work], ({ id }) => id === text).pipe(Option.orElse(() => Option.map(Schema.decodeOption(Position)(new URLSearchParams(text)), Place.Project)));
};

const project = (place: Option.Option<Place>) => place.pipe(Option.filter(Place.$is('Project')), Option.map(Struct.get('project')));

const visit = (place: Place, mode: NavigationHistoryBehavior) => {
    const target = href(place);
    history.scrollRestoration = Place.$is('Project')(place) ? 'manual' : 'auto';
    if (location.hash !== target) {
        navigation.navigate(target, { history: mode, info: silent });
    }
};

const line = () => Number.parseFloat(getComputedStyle(document.documentElement).scrollPaddingTop) || 0;

const shownComposition = (entry: Entry | undefined, stated: Composition['id'] | undefined) =>
    Array.findFirst(entry?.compositions ?? [], ({ id }) => id === stated).pipe(
        Option.orElse(() => Array.head(entry?.compositions ?? [])),
        Option.map(Struct.get('id')),
    );

const toHashEvent = (hash: string, entryIds: readonly Entry['id'][]): typeof NavigationEvent.Type => {
    const parsed = read(hash).pipe(
        Option.filter(Place.$is('Project')),
        Option.filter(({ project: id }) => entryIds.includes(id)),
    );
    return Option.match(parsed, {
        onNone: () => ({ _tag: 'HashChanged', project: null }),
        onSome: ({ project: id, composition }) => ({ _tag: 'HashChanged', project: id, ...(composition === undefined ? {} : { composition }) }),
    });
};

const findChapter = (root: HTMLElement, id: Entry['id']): HTMLElement | null => root.querySelector<HTMLElement>(`[data-chapter-id="${CSS.escape(id)}"]`);

const settleScroll = (root: HTMLElement, from: Option.Option<Place>) => {
    const destination = read(location.hash);
    const arrived = project(destination);
    const mounted = Option.flatMap(arrived, (id) => Option.fromNullOr(findChapter(root, id)));
    Option.match(mounted, {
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
    });
};

const disconnectObserver = (observer: IntersectionObserver) => {
    observer.disconnect();
};

const makeSettledListener =
    (root: HTMLElement) =>
    ({ from }: NavigationCurrentEntryChangeEvent) =>
        settleScroll(root, read(new URL(from.url ?? location.href).hash));

const sameEntryIds = (next: readonly Entry['id'][], prev: readonly Entry['id'][]): boolean => next.length === prev.length && next.every((id, index) => id === prev[index]);

const runNavigationAction = (root: HTMLElement, action: typeof NavigationAction.Type) => {
    NavigationAction.match(action, {
        SelectComposition: ({ project: id, composition }) => {
            visit(Place.Project({ project: id, composition }), 'push');
        },
        JumpToEntry: ({ project: id, composition }) => {
            visit(Place.Project({ project: id, composition }), 'push');
            const chapter = findChapter(root, id);
            if (chapter !== null) {
                chapter.querySelector<HTMLElement>('.chapter-title')?.focus({ preventScroll: true });
                chapter.scrollIntoView();
            }
        },
    });
};

const MountSiteNavigation = Mount.makeStream('SiteNavigation', { args: navigationMountArgs }, (root: HTMLDivElement, initialArgs, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const events = yield* Effect.acquireRelease(Queue.make<typeof NavigationEvent.Type, Cause.Done>(), Queue.shutdown);
            const signal = yield* Effect.abortSignal;
            const runtime = {
                entryIds: initialArgs.entryIds,
                editorOpen: initialArgs.editorOpen,
                selections: initialArgs.selections,
                lastNavSeq: initialArgs.navSeq,
                held: new Set<Element>(),
                crossing: Option.none<IntersectionObserver>(),
                settledInitial: false,
            };
            const publishHash = () => {
                Queue.offerUnsafe(events, toHashEvent(location.hash, runtime.entryIds));
            };
            if (new URLSearchParams(location.search).get(SiteState.edit.name) === SiteState.edit.value) {
                Queue.offerUnsafe(events, { _tag: 'EditRequested' });
            }
            publishHash();
            const onSettled = makeSettledListener(root);
            navigation.addEventListener('currententrychange', publishHash, { signal });
            navigation.addEventListener(
                'navigate',
                (event) => {
                    if (event.info === silent && event.canIntercept) {
                        event.intercept(silent);
                    }
                    if (event.info !== silent && event.hashChange) {
                        navigation.addEventListener('currententrychange', onSettled, { once: true, signal });
                    }
                },
                { signal },
            );
            const trackVisible = () => {
                const section = root.querySelector<HTMLElement>(`#${work.id}`);
                if (section === null || runtime.editorOpen) {
                    return;
                }
                const currentProject = project(read(location.hash));
                const currentChapter = Option.flatMap(currentProject, (id) => Option.fromNullOr(findChapter(root, id)));
                const pinned = Option.exists(currentChapter, (chapter) => chapter.getBoundingClientRect().top < globalThis.innerHeight && Math.ceil(globalThis.scrollY + globalThis.innerHeight) >= document.documentElement.scrollHeight);
                if (pinned) {
                    return;
                }
                const reached = Array.findLast(runtime.entryIds, (id) => {
                    const chapter = findChapter(root, id);
                    return chapter !== null && runtime.held.has(chapter);
                });
                visit(
                    Option.match(reached, {
                        onNone: () => (section.getBoundingClientRect().top > line() ? top : work),
                        onSome: (id) => Place.Project({ project: id, composition: runtime.selections[id] }),
                    }),
                    'replace',
                );
            };
            const rebuildCrossing = () => {
                Option.match(runtime.crossing, { onNone: Function.constVoid, onSome: disconnectObserver });
                runtime.crossing = Option.none();
                runtime.held = new Set();
                const bar = root.querySelector<HTMLElement>('.sticky-bar');
                const section = root.querySelector<HTMLElement>(`#${work.id}`);
                if (bar === null || section === null) {
                    return;
                }
                document.documentElement.style.setProperty('--sticky-height', `${bar.getBoundingClientRect().height}px`);
                const margin = line();
                let seenInitial = false;
                const observer = new IntersectionObserver(
                    (records) => {
                        for (const record of records) {
                            if (record.isIntersecting) {
                                runtime.held.add(record.target);
                            } else {
                                runtime.held.delete(record.target);
                            }
                        }
                        if (!seenInitial) {
                            seenInitial = true;
                            if (!runtime.settledInitial) {
                                runtime.settledInitial = true;
                                settleScroll(root, Option.none());
                            }
                            return;
                        }
                        trackVisible();
                    },
                    { rootMargin: `${-margin}px 0px ${margin + 1 - globalThis.innerHeight}px 0px` },
                );
                observer.observe(section);
                for (const id of runtime.entryIds) {
                    const chapter = findChapter(root, id);
                    if (chapter !== null) {
                        observer.observe(chapter);
                    }
                }
                runtime.crossing = Option.some(observer);
            };
            const releaseObservers = (sized: ResizeObserver) =>
                Effect.sync(() => {
                    sized.disconnect();
                    Option.match(runtime.crossing, { onNone: Function.constVoid, onSome: disconnectObserver });
                });
            const applyChange = (next: typeof initialArgs) =>
                Effect.sync(() => {
                    const entriesChanged = !sameEntryIds(next.entryIds, runtime.entryIds);
                    runtime.entryIds = next.entryIds;
                    runtime.editorOpen = next.editorOpen;
                    runtime.selections = next.selections;
                    if (entriesChanged) {
                        rebuildCrossing();
                    }
                    if (next.navSeq > runtime.lastNavSeq && next.navAction !== null) {
                        runtime.lastNavSeq = next.navSeq;
                        runNavigationAction(root, next.navAction);
                    }
                });
            yield* Effect.acquireRelease(
                Effect.sync(() => {
                    const bar = root.querySelector<HTMLElement>('.sticky-bar');
                    const sized = new ResizeObserver(rebuildCrossing);
                    if (bar !== null) {
                        sized.observe(bar);
                    }
                    globalThis.addEventListener('resize', rebuildCrossing, { signal });
                    rebuildCrossing();
                    return sized;
                }),
                releaseObservers,
            );
            yield* changes.pipe(Stream.runForEach(applyChange), Effect.forkScoped);
            return Stream.fromQueue(events);
        }),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const SiteNavigation = Object.assign(MountSiteNavigation, {
    Action: NavigationAction,
    Event: NavigationEvent,
    shownComposition,
    topHref: href(top),
    workAnchor: { id: work.id, href: href(work) } as const,
    entryHref: ({ id }: Entry) => href(Place.Project({ project: id })),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SiteNavigation };
