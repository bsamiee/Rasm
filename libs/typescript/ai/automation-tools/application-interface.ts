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
import { Array, Context, Data, Effect, Filter, Function, HashMap, Number, Option, Predicate, Result, Stream, Struct } from 'effect';
import { McpSchema } from 'effect/ai';
import { AutomationToolsError } from '#/errors';
import { ShownImages } from '#/shown-images';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Ref = typeof InterfaceElement.Ref.Type;
type Node = ReturnType<InterfaceOutline['recall']>[number];

class ApplicationInterface extends Data.Class<{ readonly application: typeof ApplicationCatalog.Application.Type; readonly watched: typeof Instance.Watched.Type; readonly source: Effect.Effect<Option.Option<Pick<InterfaceSource<Error>, 'describe' | 'operate'>>, Error> }> {
    static readonly Current = Context.Reference<Option.Option<InterfaceOutline>>('@rasm/automation-tools/application-interface/Current', { defaultValue: Option.none });

    // --- [READS]

    current() {
        return Handle.use((handle) => handle.get(ApplicationInterface.Current)).pipe(Effect.map(Option.filter(({ instance }) => instance === this.watched.instance)));
    }

    currentOrRead() {
        return Effect.flatMap(this.current(), Option.match({ onNone: () => this.read(), onSome: Effect.succeed }));
    }

    read(scope: typeof InterfaceTree.Scope.Type = InterfaceTree.Scope.cases.application.make({})) {
        return this.#scan(scope).pipe(
            Effect.map(({ tree, outline }) => (scope._tag === 'application' ? outline : outline.narrow(tree.elements))),
            Effect.withSpan('ApplicationInterface.read', { attributes: { application: this.application.identifier, scope: scope._tag } }),
        );
    }

    readRemainingRows() {
        return Effect.gen({ self: this }, function* () {
            const collections = Option.toArray(yield* this.current()).flatMap((outline) => outline.unfilled());
            const reads = yield* Effect.forEach(
                collections,
                ({ ref, total = 0 }) =>
                    this.#readRows(ref, total).pipe(
                        Effect.result,
                        Effect.map((read) => ({ ref, total, read })),
                    ),
                { concurrency: 'unbounded' },
            );
            const filled = reads.filter(({ read }) => Result.isSuccess(read)).map(Struct.get('ref'));
            yield* Handle.use((handle) =>
                handle.update(
                    ApplicationInterface.Current,
                    Option.map((outline) => outline.fill(filled)),
                ),
            );
            return reads;
        });
    }

    #readRows(ref: Ref, total: number) {
        const readPage = Effect.fnUntraced({ self: this }, function* (from: number) {
            const { rows } = yield* AutomationTools.Limits;
            const page = yield* this.read({ _tag: 'rows', ref, from, count: Number.min(Number.max(from, rows), total - from) });
            const read = from + Option.match(page.get(ref), { onNone: () => 0, onSome: ({ element }) => InterfaceOutline.rows(element) });
            return [[read], Option.liftPredicate(read, (next) => next > from && next < total)] as const;
        });
        return Stream.paginate(0, readPage).pipe(Stream.runLast, Effect.map(Option.getOrElse(() => 0)));
    }

    #scan(scope: typeof InterfaceTree.Scope.Type) {
        return Effect.gen({ self: this }, function* () {
            const { watched, source } = this;
            const { instance } = watched;
            const [client, maps, handle] = yield* Effect.all([AutomationClient, InterfaceMaps, Handle]);
            const [map, last, linkedSource] = yield* Effect.all([maps.use(watched, Struct.get('present')), this.current(), source], { concurrency: 'unbounded' });
            const isWhole = scope._tag === 'application';
            const within = 'ref' in scope && scope._tag !== 'text' ? Option.flatMap(last, ({ sourcePaths }) => HashMap.get(sourcePaths, scope.ref)) : Option.none();
            const linked = isWhole || Option.isSome(within) ? linkedSource : Option.none();
            const scopes: readonly (typeof InterfaceTree.Scope.Type)[] = [...(isWhole || Option.isNone(linked) ? [scope] : []), ...(isWhole ? [{ _tag: 'menus' as const }] : [])];
            const [accessible = { sequence: Option.match(last, { onNone: () => 0, onSome: Struct.get('sequence') }), elements: [] }, ...menus] = yield* Effect.forEach(
                scopes,
                (each) => client.interface({ instance, scope: each, ...(each._tag === 'application' && map.known.pipe(Option.bindTo('known'), Option.getOrUndefined)) }),
                { concurrency: 'unbounded' },
            );
            const description = yield* linked.pipe(
                Option.map(({ describe }) => describe({ ...within.pipe(Option.bindTo('within'), Option.getOrUndefined) })),
                Effect.transposeOption,
            );
            const { model, sourcePaths } = yield* Option.match(description, {
                onNone: () => Effect.succeed({ model: accessible, sourcePaths: HashMap.empty<Ref, typeof InterfaceDescription.LocatorPath.Type>() }),
                onSome: (described) =>
                    Effect.flatMap(
                        maps.use(watched, ({ modify }) => modify((known) => known.learn(described))),
                        (learned) => InterfaceDescription.compose(accessible, learned, (locators) => client.intern({ instance, locators })),
                    ),
            });
            yield* maps.use(watched, ({ update }) => update((known) => known.observePointer(model.pointer)));
            const tree = { ...model, elements: Array.unionWith(model.elements, menus.flatMap(Struct.get('elements')), (left, right) => left.ref === right.ref) };
            const outline = yield* handle.modify(ApplicationInterface.Current, (current) => {
                const merged = current
                    .pipe(
                        Option.filter((prior) => prior.instance === instance),
                        Option.getOrElse(() => InterfaceOutline.make({ instance, map })),
                    )
                    .merge(tree, scope, { map, sourcePaths });
                return [merged, Option.some(merged)] as const;
            });
            return { tree, outline };
        });
    }

    // --- [LOOKUPS]

    expand(read: InterfaceOutline, path: string) {
        const isMissing = Result.match(read.resolve(path), { onFailure: Function.constTrue, onSuccess: InterfaceOutline.isUnopenedMenuItem });
        return Effect.reduce(
            isMissing ? Array.dropRight(InterfaceOutline.segments(path), 1) : [],
            () => ({ outline: read, above: Array.empty<string>() }),
            ({ outline, above }, segment) => Option.match(outline.unreadOpener(segment, above), { onNone: () => Effect.succeed(outline), onSome: ({ element: { ref } }) => this.#open({ _tag: 'menu', ref }, outline) }).pipe(Effect.map((expanded) => ({ outline: expanded, above: [...above, segment] }))),
        ).pipe(Effect.map(Struct.get('outline')));
    }

    resolve(at: Ref | string) {
        return Effect.flatMap(this.current(), (last) =>
            last.pipe(
                Option.flatMap((outline) => Result.getSuccess(outline.resolve(at))),
                Option.filter(({ live }) => live),
                Option.match({ onSome: Effect.succeed, onNone: () => (Predicate.isNumber(at) ? this.#resolveRef(at, last) : this.#resolvePath(at)) }),
            ),
        );
    }

    #open(scope: typeof InterfaceTree.Scope.Type, before: InterfaceOutline) {
        return this.#scan(scope).pipe(
            Effect.map(Struct.get('outline')),
            Effect.catchFilter(Filter.reason('AutomationError', 'notOpen'), () => Effect.succeed(before)),
        );
    }

    #resolveRef(ref: Ref, last: Option.Option<InterfaceOutline>) {
        const unvisited = Option.gen(function* () {
            const outline = yield* last;
            const { node } = yield* HashMap.get(outline.unvisited, ref);
            return { outline, container: Array.lastNonEmpty(node.containers).ref };
        });
        return Option.match(unvisited, { onNone: () => this.read(), onSome: ({ outline, container }) => this.#open({ _tag: 'container', ref: container }, outline) }).pipe(Effect.flatMap((outline) => Effect.fromResult(outline.resolve(ref))));
    }

    #resolvePath(path: string) {
        return Effect.gen({ self: this }, function* () {
            const outline = yield* this.read();
            const expanded = Result.orElse((yield* this.expand(outline, path)).resolve(path), () => outline.resolve(path));
            const reads = Result.isFailure(expanded) ? yield* this.readRemainingRows() : [];
            const filled = Array.isReadonlyArrayNonEmpty(reads) ? yield* this.current() : Option.none();
            return yield* filled.pipe(Option.match({ onNone: () => expanded, onSome: (read) => read.resolve(path) }), Effect.fromResult);
        });
    }

    resolveOrRef(at: Ref | string) {
        const resolution = Effect.map(this.resolve(at), (node): Result.Result<Node, Ref> => Result.succeed(node));
        return Predicate.isNumber(at) ? Effect.catchIf(resolution, AutomationError.hasReason('absent'), () => Effect.succeed(Result.fail(at))) : resolution;
    }

    screenPointOf({ state, within, space }: { readonly state: Instance['state']; readonly within: Ref | string | undefined; readonly space?: string | undefined }) {
        const windowOf = (at: Ref | string) =>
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
            );
        return Effect.gen({ self: this }, function* () {
            const window = yield* Option.fromUndefinedOr(within).pipe(Option.map(windowOf), Effect.transposeOption);
            const shown = yield* Handle.use((handle) => handle.get(ShownImages.Current));
            return shown.screenPointOf({ instance: this.watched.instance, state }, { window, space });
        });
    }

    intern(nodes: Array.NonEmptyReadonlyArray<Node>) {
        return Effect.gen({ self: this }, function* () {
            const { instance } = this.watched;
            const recalled = Array.dedupe(nodes.flatMap(({ live, element }) => (live || !('locator' in element) ? [] : [element.locator])));
            const refs = Array.isReadonlyArrayNonEmpty(recalled) ? yield* AutomationClient.use((client) => client.intern({ instance, locators: recalled })) : [];
            const interned = Array.zip(refs, recalled);
            yield* Array.isReadonlyArrayNonEmpty(interned)
                ? Handle.use((handle) =>
                      handle.update(
                          ApplicationInterface.Current,
                          Option.map((outline) => (outline.instance === instance ? new InterfaceOutline({ ...outline, interned: HashMap.setMany(outline.interned, interned) }) : outline)),
                      ),
                  )
                : Effect.void;
            const refByLocator = new Map(interned.map(([ref, locator]) => [locator, ref]));
            return yield* Effect.forEach(nodes, (node) =>
                node.live
                    ? Effect.succeed(node.element.ref)
                    : Effect.fromNullishOr(refByLocator.get(node.element.locator)).pipe(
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
