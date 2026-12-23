import { Array, Effect, Equal, Function, Option, Predicate, type Record, Ref, Schema, SchemaTransformation, Stream, Struct } from 'effect';
import { Command, Component, Mount } from 'effect/ui';
import { Portfolio, PortfolioComposition } from '#/model/portfolio';
import { SiteState } from '#/site/state';

// --- [VALUES] --------------------------------------------------------------------------

const silent: NavigationInterceptOptions = { scroll: 'manual', focusReset: 'manual' };
const instant: ScrollIntoViewOptions = { behavior: 'instant' };
const jump = Symbol('jump');

// --- [TYPES] ---------------------------------------------------------------------------

const Position = Schema.Struct({ project: Portfolio.Entry.fields.id, composition: Schema.optional(PortfolioComposition.fields.id) });
const Place = Schema.Union([Schema.fromURLSearchParams(Position), Schema.Literals(['top', 'work'])]);
type Place = typeof Place.Type;
const Anchor = Schema.TemplateLiteralParser(['entry-', Portfolio.Entry.fields.id]).pipe(Schema.decodeTo(Schema.toType(Portfolio.Entry.fields.id), SchemaTransformation.transform({ decode: ([, id]) => id, encode: (id) => ['entry-', id] as const })));
const [top, work] = Place.members[1].literals;
const Action = Schema.TaggedUnion({ Jump: Position.fields, Select: Position.fields, Rest: { ...Position.fields, project: Schema.Option(Position.fields.project) } });
const Event = Schema.TaggedUnion({ EditRequested: {}, HashChanged: { ...Position.fields, project: Schema.NullOr(Position.fields.project) } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePlace = Schema.decodeUnknownOption(Place);
const encodePosition = Schema.encodeOption(Place.members[0]);
const decodeAnchor = Schema.decodeUnknownOption(Anchor);
const encodeAnchor = Schema.encodeSync(Anchor);
const decodeEditing = Schema.decodeOption(SiteState.Editing);
const href = (place: Place) => `#${typeof place === 'string' ? place : Option.getOrElse(encodePosition(place), () => work)}`;

const read = (hash: string): Option.Option<Place> => {
    const text = hash.slice(1) || top;
    return decodePlace(text === top || text === work ? text : new URLSearchParams(text)).pipe(Option.orElse(() => Option.map(decodeAnchor(text), (project) => ({ project }))));
};

const position = (place: Option.Option<Place>) => Option.filter(place, (value) => typeof value !== 'string');
const projectId = (place: Option.Option<Place>) => position(place).pipe(Option.map(Struct.get('project')));

const chapterOf = (root: Element, id: (typeof Portfolio.Entry)['Type']['id']) => Option.fromNullOr(root.ownerDocument.getElementById(encodeAnchor(id)));

const visit = (place: Place, mode: NavigationHistoryBehavior): void => {
    const destination = href(place);
    history.scrollRestoration = typeof place === 'string' ? 'auto' : 'manual';
    const next = location.hash === destination ? undefined : navigation;
    next?.navigate(destination, { history: mode, info: silent });
};

const land = (root: HTMLElement, from: Option.Option<Place>): void => {
    const destination = read(location.hash);
    const arrived = projectId(destination);
    arrived.pipe(
        Option.flatMap((id) => chapterOf(root, id)),
        Option.match({
            onSome: (chapter): void => {
                history.scrollRestoration = 'manual';
                const target = Equal.equals(arrived, projectId(from)) ? undefined : chapter;
                target?.scrollIntoView(instant);
            },
            onNone: Option.exists(destination, Predicate.isString)
                ? Function.constVoid
                : () => {
                      visit(work, 'replace');
                      root.querySelector<HTMLElement>(href(work))?.scrollIntoView(instant);
                  },
        }),
    );
};

const Mounted = Mount.makeStream('SiteNavigation', { args: { entryIds: Schema.Array(Portfolio.Entry.fields.id) } }, (root: HTMLDivElement, initial, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const signal = yield* Effect.abortSignal;
            const latest = yield* Ref.make(initial.entryIds);
            navigation.addEventListener(
                'navigate',
                (event) => {
                    const landing = event.info === jump || event.sourceElement !== null ? projectId(read(new URL(event.destination.url).hash)).pipe(Option.flatMap((id) => chapterOf(root, id))) : Option.none();
                    const intercepted = event.canIntercept && (event.info === silent || Option.isSome(landing)) ? event : undefined;
                    intercepted?.intercept(silent);
                    Option.match(landing, {
                        onNone: () => {
                            const pending = event.info !== silent && event.hashChange ? navigation : undefined;
                            pending?.addEventListener('currententrychange', ({ from }) => land(root, read(new URL(from.url ?? location.href).hash)), { once: true, signal });
                        },
                        onSome: (chapter): void => {
                            history.scrollRestoration = 'manual';
                            chapter.querySelector<HTMLElement>('.chapter-title')?.focus({ preventScroll: true });
                            chapter.scrollIntoView();
                        },
                    });
                },
                { signal },
            );
            yield* Effect.sync(() => land(root, Option.none()));
            yield* changes.pipe(
                Stream.runForEach(({ entryIds }) => Ref.set(latest, entryIds)),
                Effect.forkScoped,
            );
            const changed = () =>
                position(read(location.hash)).pipe(
                    Option.filter(({ project }) => Ref.getUnsafe(latest).includes(project)),
                    Option.match({ onNone: () => Event.cases.HashChanged.make({ project: null }), onSome: (selected) => Event.cases.HashChanged.make(selected) }),
                );
            return decodeEditing(new URLSearchParams(location.search)).pipe(Option.as(Event.cases.EditRequested.make({})), Option.toArray, Stream.fromIterable, Stream.concat(Stream.fromEventListener(navigation, 'currententrychange').pipe(Stream.map(changed), Stream.prepend([changed()]))));
        }),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const SiteNavigation = Object.assign(Mounted, {
    Position,
    encodeAnchor,
    decodeAnchor,
    Event,
    Visit: Command.make('SiteNavigation.Visit', { args: { action: Action } }, ({ action }) =>
        Effect.sync(() =>
            Action.match(action, {
                Jump: (place) => {
                    navigation.navigate(href(place), { info: jump });
                },
                Select: (place) => visit(place, 'push'),
                Rest: ({ project, composition }) =>
                    visit(
                        Option.match(project, {
                            onNone: () => (Option.exists(Option.fromNullOr(document.getElementById(work)), (section) => section.getBoundingClientRect().top > (Number.parseFloat(getComputedStyle(document.documentElement).scrollPaddingTop) || 0)) ? top : work),
                            onSome: (rested) => ({ project: rested, composition }),
                        }),
                        'replace',
                    ),
            }),
        ).pipe(Effect.as(Component.noop)),
    ),
    shownComposition: (entry: (typeof Portfolio.Entry)['Type'], selections: Record.ReadonlyRecord<(typeof Portfolio.Entry)['Type']['id'], PortfolioComposition['id']>) =>
        Array.findFirst(entry.compositions, ({ id }) => id === selections[entry.id]).pipe(
            Option.orElse(() => Array.head(entry.compositions)),
            Option.map(Struct.get('id')),
        ),
    topHref: href(top),
    workAnchor: { id: work, href: href(work) },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SiteNavigation };
