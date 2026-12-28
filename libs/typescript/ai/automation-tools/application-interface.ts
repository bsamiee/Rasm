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
import { ShownImages } from '#/shown-images';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Ref = typeof InterfaceElement.Ref.Type;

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
            const collections = Option.toArray(yield* this.current()).flatMap((outline) => outline.partialCollections());
            const reads = yield* Effect.forEach(
                collections,
                ({ ref, total = 0 }) =>
                    this.#readRows(ref, total).pipe(
                        Effect.result,
                        Effect.map((read) => ({ ref, total, read })),
                    ),
                { concurrency: 'unbounded' },
            );
            const complete = reads.filter(({ read, total }) => Result.isSuccess(read) && read.success >= total).map(Struct.get('ref'));
            yield* Array.isReadonlyArrayNonEmpty(complete) ? this.update((outline) => outline.markRowsRead(complete)) : Effect.void;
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
            const isWhole = scope._tag === 'application';
            const last = yield* this.current();
            const sourcePath = 'ref' in scope && scope._tag !== 'text' ? Option.flatMap(last, ({ sourcePaths }) => HashMap.get(sourcePaths, scope.ref)) : Option.none();
            const [map, linked] = yield* Effect.all([maps.use(watched, Struct.get('get')), isWhole || Option.isSome(sourcePath) ? source : Effect.succeedNone], { concurrency: 'unbounded' });
            const scopes: readonly (typeof InterfaceTree.Scope.Type)[] = [...(isWhole || Option.isNone(linked) ? [scope] : []), ...(isWhole ? [{ _tag: 'menus' as const }] : [])];
            const [trees, description] = yield* Effect.all([
                Effect.forEach(scopes, (each) => client.interface({ instance, scope: each, ...(each._tag === 'application' && map.cachedContainers.pipe(Option.bindTo('known'), Option.getOrUndefined)) }), { concurrency: 'unbounded' }),
                linked.pipe(Option.map(({ describe }) => describe({ ...sourcePath.pipe(Option.bindTo('within'), Option.getOrUndefined) })), Effect.transposeOption),
            ], { concurrency: 'unbounded' });
            const [accessible = { sequence: Option.match(last, { onNone: () => 0, onSome: Struct.get('sequence') }), elements: [] }, ...menus] = trees;
            const { model, sourcePaths } = yield* Option.match(description, {
                onNone: () => Effect.succeed({ model: accessible, sourcePaths: HashMap.empty<Ref, typeof InterfaceDescription.LocatorPath.Type>() }),
                onSome: (described) =>
                    Effect.flatMap(
                        maps.use(watched, ({ modify }) => modify((storedMap) => storedMap.rememberOptions(described))),
                        (learned) => InterfaceDescription.compose(accessible, learned, (locators) => client.intern({ instance, locators })),
                    ),
            });
            yield* model.pointer === undefined ? Effect.void : maps.use(watched, ({ update }) => update((storedMap) => storedMap.observePointer(model.pointer)));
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
        const isMissing = Result.match(read.resolve(path), { onFailure: Function.constTrue, onSuccess: ({ live, containers: [owner] }) => !live && owner.kind === 'menu' });
        const segments = isMissing ? Array.dropRight(InterfaceOutline.segments(path), 1) : [];
        return Effect.reduce(
            segments.map((_, index) => Array.take(segments, index + 1)),
            () => read,
            (outline, above) => Option.match(outline.unreadOpener(above), { onNone: () => Effect.succeed(outline), onSome: ({ element: { ref } }) => this.#open({ _tag: 'menu', ref }, outline) }),
        );
    }

    resolve(address: Ref | string) {
        return Effect.flatMap(this.current(), (last) =>
            last.pipe(
                Option.flatMap((outline) => Result.getSuccess(outline.resolve(address))),
                Option.filter(({ live }) => live),
                Option.match({ onSome: Effect.succeed, onNone: () => (Predicate.isNumber(address) ? this.#resolveRef(address, last) : this.#resolvePath(address)) }),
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
        const stale = Option.gen(function* () {
            const outline = yield* last;
            const { node } = yield* HashMap.get(outline.staleNodes, ref);
            return { outline, container: Array.lastNonEmpty(node.containers).ref };
        });
        return Option.match(stale, { onNone: () => this.read(), onSome: ({ outline, container }) => this.#open({ _tag: 'container', ref: container }, outline) }).pipe(Effect.flatMap((outline) => Effect.fromResult(outline.resolve(ref))));
    }

    #resolvePath(path: string) {
        return Effect.gen({ self: this }, function* () {
            const outline = yield* this.read();
            const expanded = Result.orElse((yield* this.expand(outline, path)).resolve(path), () => outline.resolve(path));
            const reads = Result.isFailure(expanded) ? yield* this.readRemainingRows() : [];
            const outlineWithRows = Array.isReadonlyArrayNonEmpty(reads) ? yield* this.current() : Option.none();
            return yield* outlineWithRows.pipe(Option.match({ onNone: () => expanded, onSome: (read) => read.resolve(path) }), Effect.fromResult);
        });
    }

    resolveOrRef(address: Ref | string) {
        const resolution = Effect.map(this.resolve(address), (node): Result.Result<Parameters<InterfaceOutline['openers']>[0], Ref> => Result.succeed(node));
        return Predicate.isNumber(address) ? Effect.catchIf(resolution, AutomationError.hasReason('absent'), () => Effect.succeed(Result.fail(address))) : resolution;
    }

    resolveVisible(address: Ref | string) {
        const visible = (outline: InterfaceOutline) => Result.flatMap(outline.resolve(address), (node) => node.live ? Result.succeed({ node, outline }) : Result.fail(AutomationError.of({ _tag: 'notOpen' }, String(address))));
        return Effect.flatMap(this.current(), (current) =>
            Option.match(Option.flatMap(current, (outline) => Result.getSuccess(visible(outline))), {
                onSome: Effect.succeed,
                onNone: () => this.read().pipe(Effect.flatMap((outline) => Effect.fromResult(visible(outline)))),
            }),
        );
    }

    screenPointOf({ state, container, window: exactWindow, space }: { readonly state: Instance['state']; readonly container?: Ref | string | undefined; readonly window?: typeof InterfaceElement.WindowNumber.Type | undefined; readonly space?: string | undefined }) {
        const windowOf = (address: Ref | string) =>
            Option.match(
                Array.findFirst(Instance.windows(state), ({ number }) => number === address),
                {
                    onSome: ({ number }) => Effect.succeed(number),
                    onNone: () =>
                        this.resolveVisible(address).pipe(
                            Effect.map(({ node }) => node.containers.findLast((each) => each.window !== undefined)?.window),
                            Effect.filterOrFail(Predicate.isNumber, () => McpSchema.InvalidParams.make({ message: `No live window for ${address}` })),
                        ),
                },
            );
        return Effect.gen({ self: this }, function* () {
            const window = yield* exactWindow === undefined ? Option.fromUndefinedOr(container).pipe(Option.map(windowOf), Effect.transposeOption) : Effect.succeedSome(exactWindow);
            const images = yield* Handle.use((handle) => handle.get(ShownImages.Current));
            return images.screenPointOf({ instance: this.watched.instance, state }, { window, space });
        });
    }

    intern(locators: readonly (typeof InterfaceElement.Locator.Type)[]) {
        const { instance } = this.watched;
        return AutomationClient.use((client) => client.intern({ instance, locators })).pipe(Effect.tap((refs) => this.update((outline) => new InterfaceOutline({ ...outline, interned: HashMap.union(outline.interned, refs) }))));
    }

    update(change: (outline: InterfaceOutline) => InterfaceOutline) {
        return Handle.use((handle) =>
            handle.update(
                ApplicationInterface.Current,
                Option.map((outline) => (outline.instance === this.watched.instance ? change(outline) : outline)),
            ),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationInterface };
