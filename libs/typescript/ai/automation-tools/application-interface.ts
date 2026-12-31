import type { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import type { InterfaceElement } from '@rasm/macos-automation/interface/element';
import type { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import type { InterfaceQuery } from '@rasm/macos-automation/interface/query';
import type { InterfaceSource } from '@rasm/macos-automation/interface/source';
import { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import { Handle } from '@rasm/mcp/handle';
import { Array, Context, Data, Effect, Equal, Filter, Function, HashMap, Number, Option, Predicate, Record, Result, Stream, Struct } from 'effect';
import { McpSchema } from 'effect/ai';
import { references } from '#/references';
import { ShownImages } from '#/shown-images';
import { TargetState } from '#/target-state';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Ref = typeof InterfaceElement.Ref.Type;
type Address = Ref | string | (typeof InterfaceQuery.fields.root.schema.cases.window)['Type'];

class ApplicationInterface extends Data.Class<{
    readonly application: typeof ApplicationCatalog.Application.Type;
    readonly watch: string;
    readonly watched: typeof Instance.Watched.Type;
    readonly opening?: number;
    readonly source: Effect.Effect<Option.Option<Pick<InterfaceSource<Error>, 'describe' | 'operate'>>, Error>;
}> {
    static readonly Current = Context.Reference<Option.Option<InterfaceOutline>>('@rasm/automation-tools/application-interface/Current', { defaultValue: Option.none });

    // --- [ATTACHMENT]

    get isAttached() {
        return Effect.gen({ self: this }, function* () {
            const [client, handle] = yield* Effect.all([AutomationClient, Handle]);
            const { instance } = this.watched;
            const state = yield* handle.get(TargetState.Current);
            return state.isTarget(instance, this.opening) && Option.contains(client.watchId(instance), this.watch);
        });
    }

    get ensureAttached() {
        return Effect.flatMap(this.isAttached, (attached) => (attached ? Effect.void : Effect.fail(AutomationError.of({ _tag: 'ended' }, this.watched.instance))));
    }

    request<A, E, R>(use: (client: AutomationClient['Service']) => Effect.Effect<A, E, R>) {
        return this.ensureAttached.pipe(
            Effect.andThen(AutomationClient.use(use)),
            Effect.tap(() => this.ensureAttached),
        );
    }

    get events() {
        const { watch, watched } = this;
        return Stream.unwrap(AutomationClient.useSync(({ events, isLive }) => events.pipe(Stream.filterMap((received) => (received.event.instance === watched.instance && Option.contains(received.watch, watch) && isLive(received) ? Result.succeed(received.event) : Result.failVoid)))));
    }

    // --- [READS]

    modify<A>(change: (current: Option.Option<InterfaceOutline>) => readonly [A, Option.Option<InterfaceOutline>]) {
        return Effect.gen({ self: this }, function* () {
            const [attached, handle] = yield* Effect.all([this.isAttached, Handle]);
            return yield* handle.modify(ApplicationInterface.Current, (current): readonly [Option.Option<A>, Option.Option<InterfaceOutline>] => {
                const [value, next] = change(Option.filter(current, ({ watch }) => watch === this.watch));
                return attached ? [Option.some(value), Option.orElse(next, () => current)] : [Option.none(), current];
            });
        }).pipe(Effect.tx);
    }

    current() {
        return Effect.map(
            this.modify((outline) => [outline, Option.none()]),
            Option.flatten,
        );
    }

    update(change: (outline: InterfaceOutline) => InterfaceOutline) {
        return Effect.asVoid(this.modify((current) => [undefined, Option.map(current, change)]));
    }

    currentOrRead() {
        return Effect.flatMap(this.current(), Option.match({ onNone: () => this.read(), onSome: Effect.succeed }));
    }

    read(scope: typeof InterfaceTree.Scope.Type = InterfaceTree.Scope.cases.application.make({})) {
        return this.#scan(scope).pipe(
            Effect.map(({ tree, outline }) => (scope._tag === 'application' ? outline : outline.narrow(tree))),
            Effect.withSpan('ApplicationInterface.read', { attributes: { application: this.application.identifier, scope: scope._tag } }),
        );
    }

    readRemainingRows() {
        return Effect.gen({ self: this }, function* () {
            const { rows } = yield* AutomationTools.Limits;
            const collections = Option.toArray(yield* this.current()).flatMap((outline) => outline.partialCollections());
            const reads = yield* Effect.forEach(
                collections,
                (collection) => {
                    const { ref, total } = collection;
                    const isSame = Equal.equals(Struct.omit(collection, ['sequence']));
                    const pages = Stream.paginate(0, (from) => {
                        const scope = InterfaceTree.Scope.cases.rows.make({ ref, from, count: Number.min(Number.max(from, rows), total - from) });
                        return Effect.map(this.read(scope), (outline) => {
                            const { end, next } = outline.page(scope, total);
                            const row = Option.filter(outline.collection(ref), (each) => end > from && isSame(Struct.omit(each, ['sequence'])));
                            return [Option.toArray(row).map((read) => ({ read, end })), Option.isSome(row) ? next : Option.none()] as const;
                        });
                    });
                    return pages.pipe(
                        Stream.runLast,
                        Effect.result,
                        Effect.map((page) => ({ ref, total, page })),
                    );
                },
                { concurrency: 'unbounded' },
            );
            const complete = Array.getSomes(
                reads.map(({ total, page }) =>
                    Option.flatten(Result.getSuccess(page)).pipe(
                        Option.filter(({ end }) => end >= total),
                        Option.map(Struct.get('read')),
                    ),
                ),
            );
            yield* Array.isReadonlyArrayNonEmpty(complete) ? this.update((outline) => outline.markRowsRead(complete)) : Effect.void;
            return reads.map(({ page, ...collection }) => ({ ...collection, read: Result.map(page, Option.match({ onNone: () => 0, onSome: Struct.get('end') })) }));
        });
    }

    learn(build: InterfaceMap['build'], change: (map: InterfaceMap) => InterfaceMap) {
        return Effect.gen({ self: this }, function* () {
            const [client, maps] = yield* Effect.all([AutomationClient, InterfaceMaps]);
            const { watch, watched } = this;
            yield* maps.use(watched, ({ update }) => update((stored) => (Option.contains(client.watchId(watched.instance), watch) && Equal.equals(stored.build, build) ? change(stored) : stored)));
        });
    }

    #scan(scope: typeof InterfaceTree.Scope.Type) {
        return Effect.gen({ self: this }, function* () {
            const { watched, source } = this;
            const { instance } = watched;
            const maps = yield* InterfaceMaps;
            const isWhole = scope._tag === 'application';
            const last = yield* this.current();
            const sourcePath = 'ref' in scope && scope._tag !== 'text' ? Option.flatMap(last, ({ sourcePaths }) => HashMap.get(sourcePaths, scope.ref)) : Option.none();
            const [map, linked] = yield* Effect.all([maps.use(watched, Struct.get('get')), isWhole || Option.isSome(sourcePath) ? source : Effect.succeedNone], { concurrency: 'unbounded' });
            const [accessible, description] = yield* Effect.all(
                [
                    isWhole || Option.isNone(linked)
                        ? this.request((client) => client.interface({ instance, scope, ...(isWhole && map.cachedContainers.pipe(Option.bindTo('known'), Option.getOrUndefined)) }))
                        : Effect.succeed<InterfaceTree>({ sequence: Option.match(last, { onNone: () => 0, onSome: Struct.get('sequence') }), elements: [] }),
                    Effect.transposeOption(Option.map(linked, ({ describe }) => describe(Record.getSomes({ within: sourcePath })))),
                ],
                { concurrency: 'unbounded' },
            );
            const { model, sourcePaths } = yield* Option.match(description, {
                onNone: () => Effect.succeed({ model: accessible, sourcePaths: HashMap.empty<Ref, typeof InterfaceDescription.LocatorPath.Type>() }),
                onSome: (described) => InterfaceDescription.compose(accessible, map.rememberOptions(described)[0], (locators) => this.request((client) => client.intern({ instance, locators }))),
            });
            const merged = yield* this.modify((current) => {
                const next = Option.getOrElse(current, () => InterfaceOutline.make({ instance, watch: this.watch, map })).merge(model, scope, { map, sourcePaths });
                return [next, Option.some(next)];
            });
            const outline = yield* Effect.fromOption(merged, () => AutomationError.of({ _tag: 'ended' }, instance));
            const accepted = new Set(outline.narrow(model).containers.flatMap(({ ref }) => Option.toArray(HashMap.get(sourcePaths, ref))));
            const learned = Option.filter(
                Option.map(description, (described) => ({ ...described, containers: described.containers.filter(({ locator }) => accepted.has(locator)) })),
                ({ containers }) => Array.isReadonlyArrayNonEmpty(containers),
            );
            const pointer = isWhole && outline.pointer === model.pointer ? model.pointer : undefined;
            yield* Option.isSome(learned) || pointer !== undefined ? this.learn(map.build, (stored) => Option.match(learned, { onNone: () => stored, onSome: (described) => stored.rememberOptions(described)[1] }).observePointer(pointer)) : Effect.void;
            return { tree: model, outline };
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
        return Effect.gen({ self: this }, function* () {
            const last = yield* this.current();
            const found = Option.flatMap(last, (outline) => Result.getSuccess(outline.visible(address)));
            return yield* Option.match(found, { onSome: ({ node }) => Effect.succeed(node), onNone: () => (Predicate.isNumber(address) ? this.#resolveRef(address, last) : this.#resolvePath(address)) });
        });
    }

    #open(scope: typeof InterfaceTree.Scope.Type, before: InterfaceOutline) {
        return this.#scan(scope).pipe(
            Effect.map(Struct.get('outline')),
            Effect.catchFilter(Filter.reason('AutomationError', 'notOpen'), () => Effect.succeed(before)),
        );
    }

    #resolveRef(ref: Ref, last: Option.Option<InterfaceOutline>) {
        const stale = Option.flatMap(last, (outline) => Option.map(HashMap.get(outline.staleNodes, ref), ({ node }) => this.#open({ _tag: 'container', ref: Array.lastNonEmpty(node.containers).ref }, outline)));
        return Effect.flatMap(
            Option.getOrElse(stale, () => this.read()),
            (outline) => Effect.fromResult(outline.resolve(ref)),
        );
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
        const resolution = Effect.map(this.resolve(address), (node): Result.Result<ReturnType<InterfaceOutline['find']>[number], Ref> => Result.succeed(node));
        return Predicate.isNumber(address) ? Effect.catchIf(resolution, AutomationError.hasReason('absent'), () => Effect.succeed(Result.fail(address))) : resolution;
    }

    resolveVisible(address: Ref | string) {
        return Effect.gen({ self: this }, function* () {
            const found = Option.flatMap(yield* this.current(), (outline) => Result.getSuccess(outline.visible(address)));
            return Option.isSome(found) ? found.value : yield* Effect.fromResult((yield* this.read()).visible(address));
        });
    }

    // --- [REFERENCES]

    static readonly issue = Effect.fnUntraced(function* (result: unknown, { owner = Option.none(), clipboard, read, replace = true }: { readonly owner?: Option.Option<Instance['instance']>; readonly clipboard?: typeof InterfaceElement.Locator.Type; readonly read?: InterfaceOutline; readonly replace?: boolean } = {}) {
        const [client, handle] = yield* Effect.all([AutomationClient, Handle]);
        const current = yield* handle.get(ApplicationInterface.Current);
        yield* handle.update(TargetState.Current, (state) =>
            Array.fromIterable(Map.groupBy(references(result, owner), ([instance]) => instance)).reduce((issued, [instance, shown]) => {
                const outline = Option.filter(
                    Option.orElse(Option.fromUndefinedOr(read), () => current),
                    (each) => each.instance === instance,
                );
                const watch = Option.orElse(Option.flatMapNullishOr(outline, Struct.get('watch')), () => client.watchId(instance));
                const locatorOf = (ref: Ref) => Option.orElse(Option.fromUndefinedOr(clipboard), () => Option.flatMap(outline, (each) => each.locator(ref)));
                const originOf = (ref: Ref) => Option.map(locatorOf(ref), (locator) => ({ _tag: clipboard === undefined ? ('element' as const) : ('clipboard' as const), locator }));
                return issued.issue(instance, new Set(shown.map(([, ref]) => ref)), { watch, originOf, replace });
            }, state),
        );
    }, Effect.tx);

    reference(ref: Ref): Effect.Effect<Ref | { readonly clipboard: Ref }, Error, AutomationClient | InterfaceMaps | Handle> {
        const refusal = AutomationError.of({ _tag: 'notOpen' }, `reference ${ref}`);
        return Effect.gen({ self: this }, function* () {
            const { instance } = this.watched;
            const issued = (yield* Handle.use((handle) => handle.get(TargetState.Current))).issuedTo(instance, ref);
            yield* Option.isNone(issued) ? ApplicationInterface.issue({ instance, ref }, { replace: false }) : Effect.void;
            const isCurrent = Option.match(issued, { onNone: () => true, onSome: ({ watch }) => Option.contains(watch, this.watch) });
            const origin = Option.flatMap(issued, Struct.get('origin'));
            const restore = Effect.gen({ self: this }, function* () {
                const { _tag, locator } = yield* Effect.fromOption(origin, () => refusal);
                yield* _tag === 'clipboard'
                    ? Effect.filterOrFail(
                          this.request((client) => client.pasteboard({ content: false })),
                          (board) => board.locator === locator,
                          () => refusal,
                      )
                    : Effect.void;
                return { _tag, ref: yield* Effect.fromOption(HashMap.get(yield* this.intern([locator]), locator), () => refusal), locator };
            });
            const located = yield* isCurrent ? Effect.succeed({ _tag: Option.getOrUndefined(origin)?._tag, ref }) : restore;
            const isLocated = (outline: InterfaceOutline, locator: string) => !HashMap.has(outline.staleNodes, located.ref) && outline.locate(locator).every((node, index) => index === 0 && node.live && node.element.ref === located.ref);
            yield* 'locator' in located && located._tag === 'element'
                ? Effect.filterOrFail(
                      this.read(),
                      (outline) => outline.isOpen(located.ref) && isLocated(outline, located.locator),
                      () => refusal,
                  )
                : Effect.void;
            return located._tag === 'clipboard' ? { clipboard: located.ref } : located.ref;
        });
    }

    element(ref: Ref) {
        return Effect.filterOrFail(this.reference(ref), Predicate.isNumber, () => AutomationError.of({ _tag: 'notOpen' }, `reference ${ref}`));
    }

    address(address: Address, { state }: Pick<Instance, 'state'>): Effect.Effect<{ readonly window: number } | { readonly element: Ref | string }, Error, AutomationClient | InterfaceMaps | Handle> {
        return Effect.gen({ self: this }, function* () {
            const issued = Predicate.isNumber(address) ? (yield* Handle.use((handle) => handle.get(TargetState.Current))).issuedTo(this.watched.instance, address) : Option.none();
            const isElement = Option.exists(issued, ({ watch, origin }) => Option.isSome(origin) || !Option.contains(watch, this.watch));
            const window = Predicate.isObjectKeyword(address) ? address.id : address;
            const isWindow = Predicate.isNumber(window) && (Predicate.isObjectKeyword(address) || (!isElement && Instance.windows(state).some(({ number }) => number === window)));
            return isWindow ? { window } : { element: Predicate.isNumber(window) ? yield* this.element(window) : window };
        });
    }

    screenPointOf({ state, container, window: exactWindow, space }: Pick<Instance, 'state'> & { readonly container?: Address | undefined; readonly window?: typeof InterfaceElement.WindowNumber.Type | undefined; readonly space?: string | undefined }) {
        const windowOf = (given: Address) =>
            Effect.flatMap(this.address(given, { state }), (selected) =>
                'window' in selected
                    ? Effect.succeed(selected.window)
                    : this.resolveVisible(selected.element).pipe(
                          Effect.map(({ node }) => InterfaceOutline.windowOf(node)),
                          Effect.filterOrFail(Predicate.isNumber, () => McpSchema.InvalidParams.make({ message: `No live window for ${selected.element}` })),
                      ),
            );
        return Effect.gen({ self: this }, function* () {
            const window = yield* exactWindow === undefined ? Option.fromUndefinedOr(container).pipe(Option.map(windowOf), Effect.transposeOption) : Effect.succeedSome(exactWindow);
            const { instance } = this.watched;
            const [images, latest] = yield* this.request((client) =>
                Effect.map(
                    Handle.use((handle) => handle.get(ShownImages.Current)),
                    (shown) => [shown, client.listed(instance)] as const,
                ),
            );
            return images.screenPointOf({ watch: this.watch, instance, state, latest: Option.getOrUndefined(latest)?.state }, { window, space });
        });
    }

    intern(locators: readonly (typeof InterfaceElement.Locator.Type)[]) {
        const { instance } = this.watched;
        return this.request((client) => client.intern({ instance, locators })).pipe(Effect.tap((refs) => this.update((outline) => new InterfaceOutline({ ...outline, interned: HashMap.union(outline.interned, refs) }))));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationInterface };
