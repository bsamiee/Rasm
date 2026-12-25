import type { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import type { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import type { InterfaceSource } from '@rasm/macos-automation/interface/source';
import { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import { Handle } from '@rasm/mcp/handle';
import { Array, Context, Data, Effect, Filter, Function, HashMap, Number, Option, Predicate, Result, Struct } from 'effect';
import { McpSchema } from 'effect/ai';
import { AutomationToolsError } from '#/errors';
import { ShownImages } from '#/shown-images';

// --- [VALUES] --------------------------------------------------------------------------

const APPLICATION = InterfaceTree.Scope.cases.application.make({});

// --- [TYPES] ---------------------------------------------------------------------------

type Ref = typeof InterfaceElement.Ref.Type;
type Node = ReturnType<InterfaceOutline['recall']>[number];

class ApplicationInterface extends Data.Class<{ readonly application: typeof ApplicationCatalog.Application.Type; readonly live: typeof Instance.Watched.Type; readonly source: Effect.Effect<Option.Option<Pick<InterfaceSource<Error>, 'describe' | 'operate'>>, Error> }> {
    static readonly Current = Context.Reference<Option.Option<InterfaceOutline>>('@rasm/automation-tools/application-interface/Current', { defaultValue: Option.none });

    // --- [READS]

    last() {
        return Handle.use((handle) => handle.get(ApplicationInterface.Current)).pipe(Effect.map(Option.filter(({ instance }) => instance === this.live.instance)));
    }

    read(scope: typeof InterfaceTree.Scope.Type = APPLICATION) {
        return Effect.map(this.#scan(scope), ({ stated, held }) => (scope._tag === 'application' ? held : held.narrow(stated.elements)));
    }

    held() {
        return Effect.flatMap(this.last(), Option.match({ onNone: () => this.read(), onSome: Effect.succeed }));
    }

    fill() {
        return Effect.gen({ self: this }, function* () {
            const pages = yield* Effect.forEach(
                Option.toArray(yield* this.last()).flatMap((last) => last.unfilled()),
                ({ ref, total = 0 }) =>
                    this.read({ _tag: 'rows', ref, from: 0, count: Number.min(total, 200) }).pipe(
                        Effect.map((page) => Option.match(page.get(ref), { onNone: () => 0, onSome: ({ element }) => InterfaceOutline.rows(element) })),
                        Effect.result,
                        Effect.map((read) => ({ ref, total, read })),
                    ),
                { concurrency: 4 },
            );
            yield* Handle.use((handle) =>
                handle.update(
                    ApplicationInterface.Current,
                    Option.map((held) => held.fill(pages.filter(({ read }) => Result.isSuccess(read)).map(Struct.get('ref')))),
                ),
            );
            return pages;
        });
    }

    #scan(scope: typeof InterfaceTree.Scope.Type) {
        return Effect.gen({ self: this }, function* () {
            const { live, source } = this;
            const { instance } = live;
            const [client, maps, handle] = yield* Effect.all([AutomationClient, InterfaceMaps, Handle]);
            const [map, last, linkedSource] = yield* Effect.all([maps.use(live, Struct.get('present')), this.last(), source], { concurrency: 'unbounded' });
            const whole = scope._tag === 'application';
            const within = 'ref' in scope && scope._tag !== 'text' ? Option.flatMap(last, ({ sourcePaths }) => HashMap.get(sourcePaths, scope.ref)) : Option.none();
            const linked = whole || Option.isSome(within) ? linkedSource : Option.none();
            const scopes = [...(whole || Option.isNone(linked) ? [scope] : []), ...(whole ? [InterfaceTree.Scope.cases.menus.make({})] : [])];
            const [accessible = { sequence: Option.match(last, { onNone: () => 0, onSome: ({ tree }) => tree.sequence }), elements: [] }, ...menus] = yield* Effect.forEach(
                scopes,
                (each) => client.interface({ instance, scope: each, ...(each._tag === 'application' && map.known.pipe(Option.bindTo('known'), Option.getOrUndefined)) }),
                { concurrency: 'unbounded' },
            );
            const stating = yield* linked.pipe(
                Option.map(({ describe }) => describe({ ...within.pipe(Option.bindTo('within'), Option.getOrUndefined) })),
                Effect.transposeOption,
            );
            const { model, sourcePaths } = yield* Option.match(stating, {
                onNone: () => Effect.succeed({ model: accessible, sourcePaths: HashMap.empty<Ref, typeof InterfaceDescription.LocatorPath.Type>() }),
                onSome: (described) =>
                    Effect.flatMap(
                        maps.use(live, ({ modify }) => modify((held) => held.learn(described))),
                        (learned) => InterfaceDescription.compose(accessible, learned, (locators) => client.intern({ instance, locators })),
                    ),
            });
            yield* maps.use(live, ({ update }) => update((held) => held.observePointer(model.pointer)));
            const stated = { ...model, elements: Array.unionWith(model.elements, menus.flatMap(Struct.get('elements')), (left, right) => left.ref === right.ref) };
            return {
                stated,
                held: yield* handle.modify(ApplicationInterface.Current, (state) => {
                    const merged = state
                        .pipe(
                            Option.filter((prior) => prior.instance === instance),
                            Option.getOrElse(() => InterfaceOutline.make({ instance, map })),
                        )
                        .merge(stated, scope, { map, sourcePaths });
                    return [merged, Option.some(merged)] as const;
                }),
            };
        });
    }

    // --- [LOOKUPS]

    expand(read: InterfaceOutline, path: string) {
        const isMissing = Result.match(read.resolve(path), { onFailure: Function.constTrue, onSuccess: InterfaceOutline.isUnopenedMenuItem });
        return Effect.reduce(
            isMissing ? Array.dropRight(InterfaceOutline.segments(path), 1) : [],
            () => ({ index: read, above: Array.empty<string>() }),
            ({ index, above }, segment) =>
                Option.match(index.unreadOpener(segment, above), {
                    onNone: () => Effect.succeed(index),
                    onSome: ({ element: { ref } }) =>
                        this.#scan({ _tag: 'menu', ref }).pipe(
                            Effect.map(Struct.get('held')),
                            Effect.catchFilter(Filter.reason('AutomationError', 'notOpen'), () => Effect.succeed(index)),
                        ),
                }).pipe(Effect.map((expanded) => ({ index: expanded, above: [...above, segment] }))),
        ).pipe(Effect.map(Struct.get('index')));
    }

    resolve(at: Ref | string) {
        return Effect.flatMap(this.last(), (last) =>
            last.pipe(
                Option.flatMap((held) => Result.getSuccess(held.resolve(at))),
                Option.filter(({ live }) => live),
                Option.match({ onSome: Effect.succeed, onNone: () => (Predicate.isNumber(at) ? this.#seek(at, last) : this.#follow(at)) }),
            ),
        );
    }

    #seek(ref: Ref, last: Option.Option<InterfaceOutline>) {
        const lapsed = Option.gen(function* () {
            const held = yield* last;
            const { node } = yield* HashMap.get(held.unvisited, ref);
            return { held, container: Array.lastNonEmpty(node.containers).ref };
        });
        return Option.match(lapsed, {
            onNone: () => this.read(),
            onSome: ({ held, container }) =>
                this.#scan({ _tag: 'container', ref: container }).pipe(
                    Effect.map(Struct.get('held')),
                    Effect.catchFilter(Filter.reason('AutomationError', 'notOpen'), () => Effect.succeed(held)),
                ),
        }).pipe(Effect.flatMap((index) => Effect.fromResult(index.resolve(ref))));
    }

    #follow(path: string) {
        return Effect.gen({ self: this }, function* () {
            const index = yield* this.read();
            const expanded = Result.orElse((yield* this.expand(index, path)).resolve(path), () => index.resolve(path));
            const pages = Result.isFailure(expanded) ? yield* this.fill() : [];
            const filled = Array.isReadonlyArrayNonEmpty(pages) ? yield* this.last() : Option.none();
            return yield* filled.pipe(Option.match({ onNone: () => expanded, onSome: (now) => now.resolve(path) }), Effect.fromResult);
        });
    }

    resolveOrRef(at: Ref | string) {
        const reached = Effect.map(this.resolve(at), (node): Result.Result<Node, Ref> => Result.succeed(node));
        return Predicate.isNumber(at) ? Effect.catchIf(reached, AutomationError.hasReason('absent'), () => Effect.succeed(Result.fail(at))) : reached;
    }

    screenPointOf({ state, within, space }: { readonly state: Instance['state']; readonly within: Ref | string | undefined; readonly space?: string | undefined }) {
        return Effect.gen({ self: this }, function* () {
            const { instance } = this.live;
            const window = yield* Option.fromUndefinedOr(within).pipe(
                Option.map((at) =>
                    Option.match(
                        Array.findFirst(Instance.windows(state), ({ number }) => number === at),
                        {
                            onSome: ({ number }) => Effect.succeed(number),
                            onNone: () =>
                                this.resolve(at).pipe(
                                    Effect.map((node) => (node.live ? node.containers.findLast((each) => each.window !== undefined)?.window : undefined)),
                                    Effect.filterOrFail(Predicate.isNumber, () => McpSchema.InvalidParams.make({ message: `No live window for ${at}` })),
                                ),
                        },
                    ),
                ),
                Effect.transposeOption,
            );
            return (yield* Handle.use((handle) => handle.get(ShownImages.Current))).screenPointOf({ instance, state }, { window, space });
        });
    }

    intern(nodes: Array.NonEmptyReadonlyArray<Node>) {
        return Effect.gen({ self: this }, function* () {
            const { instance } = this.live;
            const recalled = Array.dedupe(nodes.flatMap(({ live, element }) => (live || !('locator' in element) ? [] : [element.locator])));
            const refs = Array.isReadonlyArrayNonEmpty(recalled) ? yield* AutomationClient.use((client) => client.intern({ instance, locators: recalled })) : [];
            const interned = Array.zip(refs, recalled);
            yield* Array.isReadonlyArrayNonEmpty(interned)
                ? Handle.use((handle) =>
                      handle.update(
                          ApplicationInterface.Current,
                          Option.map((held) => (held.instance === instance ? new InterfaceOutline({ ...held, interned: HashMap.setMany(held.interned, interned) }) : held)),
                      ),
                  )
                : Effect.void;
            const placed = new Map(interned.map(([ref, locator]) => [locator, ref]));
            return yield* Effect.forEach(nodes, (node) =>
                node.live
                    ? Effect.succeed(node.element.ref)
                    : Effect.fromNullishOr(placed.get(node.element.locator)).pipe(
                          Effect.mapError(() =>
                              AutomationToolsError.of(
                                  { _tag: 'NotInterned' },
                                  Option.getOrElse(Option.firstSomeOf([node.uniquePath, node.path]), () => node.element.kind),
                              ),
                          ),
                      ),
            );
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationInterface };
