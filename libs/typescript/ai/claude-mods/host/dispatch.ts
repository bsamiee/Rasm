import type { ApiContentBlock, Args, ElementName, EventResult, Frozen, PaneCloseInput, RenderElement, RenderInput, ToolCallResult, UiPointerInput } from 'claude-code';
import { Array, Cause, Context, Effect, FiberSet, Match, Option, Predicate, PubSub, Record, Ref, Stream, Struct, SubscriptionRef } from 'effect';
import type { Prompt } from 'effect/ai';
import type { HttpClient } from 'effect/http';
import { ModError } from '#/errors';
import { SessionState } from '#/host/session-state';
import { toContentSource } from '#/host/to-content-source';
import type { Mod } from '#/mod';
import { CurrentToolCall } from '#/session/current-tool-call';
import { ModElement } from '#/session/element';
import { Engine } from '#/session/engine';

// --- [TYPES] ---------------------------------------------------------------------------

type Proceed<I, O> = (input: I) => Effect.Effect<O, ModError>;

class Dispatch extends Context.Service<Dispatch>()('@rasm/claude-mods/host/dispatch', {
    make: Effect.fnUntraced(function* <A, S>({ agents = {}, commands = {}, render, toolkit }: Mod<A, S>['declared']) {
        const [{ plugin, session, ui }, { bands, drawnPanes, place, placedRows }, context, handlers, runPromise, latest] = yield* Effect.all([Engine, SessionState, Effect.context<Mod<A, S>['Services']>(), toolkit ?? Effect.undefined, FiberSet.makeRuntimePromise<Mod<A, S>['Services']>(), Ref.make(Option.none<S>())]);
        const redraw = ui.invalidate('ui.render');
        yield* Stream.changes(render?.state ?? Stream.empty).pipe(
            Stream.runForEach((value) => Effect.andThen(Ref.set(latest, Option.some(value)), redraw)),
            Effect.catchCause((cause) => Effect.logWarning('render state stream failed', cause)),
            Effect.forkScoped,
        );
        yield* session.onEnd(() => SubscriptionRef.set(placedRows, {}));
        yield* session.onCompact(() =>
            SubscriptionRef.update(
                placedRows,
                Record.filter((row) => row.fullscreen || Struct.keys(row.onScreen).some((surface) => surface !== 'terminal')),
            ),
        );

        const provide = <X, E>(effect: Effect.Effect<X, E, Mod<A, S>['Services']>): Effect.Effect<X, E> => Effect.updateContext(effect, (caller: Context.Context<never>) => Context.merge(caller, context));

        const handle = (effect: Effect.Effect<unknown, object, Mod<A, S>['Services']>, e: unknown) =>
            runPromise(Effect.catchCause(effect, (cause) => Effect.logWarning('element handler failed', cause).pipe(Effect.annotateLogs(Predicate.isReadonlyObject(e) ? Struct.pick(e, ['element', 'component', 'requestId', 'surface']) : {}))));

        const drawRow = <E extends Frozen<RenderInput>>(row: { draw(e: Frozen<RenderInput>, state: S, next: (rewrite?: object) => Effect.Effect<RenderElement, ModError>): ReturnType<NonNullable<NonNullable<typeof render>['Pane']>[string]['draw']> }['draw'] | undefined, e: E, proceed: Proceed<E, RenderElement>) =>
            Effect.flatMap(Ref.get(latest), (current) => {
                const drawNext = (rewrite?: object) => proceed(rewrite === undefined ? e : { ...e, props: { ...e.props, ...rewrite } });
                return Option.match(Option.all({ draw: Option.fromUndefinedOr(row), state: current }), {
                    onNone: () => drawNext(),
                    onSome: ({ draw, state }) =>
                        draw(e, state, drawNext).pipe(
                            Effect.filterOrElse(
                                (tree): tree is RenderElement => !isElement(tree),
                                (tree) => Effect.map(ui.resolve(e), (table) => lower(table, handle, tree)),
                            ),
                            Effect.catchCause((cause) => Effect.andThen(Effect.logWarning('component render failed', cause).pipe(Effect.annotateLogs({ component: e.component, request: e.requestId })), drawNext())),
                        ),
                });
            });

        const drawBand = (e: Frozen<RenderInput<'AbovePrompt'>>, proceed: Proceed<Frozen<RenderInput<'AbovePrompt'>>, RenderElement>) =>
            Effect.flatMap(Ref.get(bands), (groups) =>
                Array.match(e.props.hasSurvey ? [] : Record.toEntries(Record.fromEntries(Record.values(groups).flatMap(Record.toEntries))), {
                    onEmpty: () => proceed(e),
                    onNonEmpty: (rows) => Effect.map(ui.resolve(e), (table) => lower<never>(table, handle, ModElement.Box({ flexDirection: 'column', children: rows.map(([key, { label, onPress }]) => ModElement.Button({ key, label, onPress: () => onPress })) }))),
                }),
            );

        const names = new Map(Record.toEntries(plugin.tools).map(([key, name]) => [name, key]));
        const hidden = new Set(Record.keys(Record.filter(agents, ({ isOffered }) => isOffered === false)).map((key) => plugin.agents[key]));
        return {
            draw: (e: Frozen<RenderInput>, proceed: Proceed<Frozen<RenderInput>, RenderElement>) =>
                Match.value(e).pipe(
                    Match.discriminators('component')({
                        AbovePrompt: (above) => drawRow(render?.AbovePrompt, above, (input) => drawBand(input, proceed)),
                        Backdrop: (scene) => drawRow(scene.props.plugin === plugin.name ? render?.Backdrop?.[scene.props.scene]?.draw : undefined, scene, proceed),
                        Pane: (pane) => Effect.ensuring(drawRow(render?.Pane?.[pane.requestId]?.draw, pane, proceed), PubSub.publish(drawnPanes, pane.requestId)),
                        Placed: (row) => {
                            const { id, onScreen } = row.props;
                            const record = place(id, row.requestId, (previous) => ({ ...(row.surface === 'terminal' && { fullscreen: row.viewport?.isFullscreen === true }), onScreen: { ...Struct.omit(previous.onScreen, [row.surface]), ...(onScreen !== undefined && { [row.surface]: Option.fromNullOr(onScreen) }) } }));
                            return row.props.plugin === plugin.name ? Effect.andThen(record, drawRow(render?.Placed, row, proceed)) : proceed(row);
                        },
                    }),
                    Match.orElse((other) => drawRow(render?.[other.component], other, proceed)),
                    provide,
                ),
            onPointer: (e: Frozen<UiPointerInput>) =>
                Effect.flatMap(Ref.get(latest), (current) =>
                    Option.match(Option.all({ handlePointer: Option.fromUndefinedOr(render?.Backdrop?.[e.scene]?.pointer), state: current }), {
                        onNone: () => Effect.void,
                        onSome: ({ handlePointer, state }) => Effect.andThen(Effect.ignore(handlePointer(e, state), { log: 'Warn', message: 'backdrop pointer handler failed' }), redraw),
                    }),
                ).pipe(provide),
            beforeClose: ({ id }: Pick<PaneCloseInput, 'id'>) =>
                Effect.flatMap(ui.panes(), (open) => (open.some((pane) => pane.id === id) ? (render?.Pane?.[id]?.beforeClose ?? Effect.succeed(true)) : Effect.succeed(true))).pipe(
                    Effect.tapError((error) => Effect.logWarning('pane close handler failed', Cause.fail(error)).pipe(Effect.annotateLogs({ pane: id }))),
                    Effect.orElseSucceed(() => true),
                    provide,
                ),
            isPrivateAgent: (agent: string) => hidden.has(agent),
            runCommand: (e: Frozen<Args<'command.run'>>): Effect.Effect<EventResult<'command.run'>, object> => provide(commands[e.command]?.run?.(e) ?? ModError.of({ _tag: 'Unconfigured' }, `/${e.command}`)),
            runTool: (e: Frozen<Args<'tool.run'>>, proceed: Proceed<Frozen<Args<'tool.run'>>, EventResult<'tool.run'>>): Effect.Effect<ToolCallResult, ModError> =>
                Option.match(Option.all({ key: Option.fromUndefinedOr(names.get(e.tool)), toolHandlers: Option.fromUndefinedOr(handlers) }), {
                    onNone: () => proceed(e),
                    onSome: ({ key, toolHandlers }) =>
                        Effect.gen(function* () {
                            const extension = yield* Ref.make<Parameters<CurrentToolCall['Service']['extend']>[0]>({});
                            const call = CurrentToolCall.context({ ...Struct.pick(e, ['agentId', 'tool_use_id']), extend: (more) => Ref.update(extension, (previous) => ({ ...previous, ...more })) });
                            const { encodedResult, modelOutput = [] } = yield* toolHandlers.handle(key, Struct.omit(e, ['tool', 'tool_use_id', 'agentId', 'requestMeta']), e.tool_use_id).pipe(
                                Effect.flatMap(Stream.runLast),
                                Effect.flatMap(Effect.fromOption),
                                Effect.updateContext((caller: Context.Context<never>) => Context.mergeAll(caller, context, call)),
                            );
                            const content = yield* provide(toContent(modelOutput));
                            return { ...(yield* Ref.get(extension)), result: encodedResult, ...(Array.isReadonlyArrayNonEmpty(content) && { content }) };
                        }).pipe(Effect.catchCause((cause) => Effect.as(Effect.logWarning('tool failed', cause).pipe(Effect.annotateLogs({ tool: key })), { deny: Cause.prettyErrors(cause).map(Struct.get('message')).join('; ') }))),
                }),
        };
    }),
}) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isElement = <T>(value: T): value is Extract<T, ModElement<unknown>> => Predicate.hasProperty(value, '_tag') && Predicate.isString(value._tag) && !Predicate.hasProperty(value, 'type');

const lower = <R>(table: Partial<Record.ReadonlyRecord<ElementName, { make(props: object): RenderElement }['make']>>, handle: (effect: Effect.Effect<unknown, object, R>, e: unknown) => Promise<unknown>, node: ModElement<R>): RenderElement => {
    const { _tag, children } = node;
    const childElements = Array.ensure(children ?? []).map((child) => (isElement(child) ? lower(table, handle, child) : child));
    const build = table[_tag];
    return build === undefined
        ? Fragment({ children: childElements.map((child) => (Predicate.isNumber(child) ? `${child}` : child)).filter((child) => Predicate.isString(child) || Predicate.isObject(child)) })
        : build({
              ...Record.map<string, { handle(...args: readonly unknown[]): Effect.Effect<unknown, object, R> }['handle'] | string | number | boolean | readonly unknown[] | Readonly<Record<string, unknown>> | undefined, unknown>({ ...Struct.omit(node, ['_tag', 'children']) }, (value) =>
                  Predicate.isFunction(value) ? (...args: readonly unknown[]) => handle(value(...args), args.at(-1)) : value,
              ),
              ...(children !== undefined && { children: childElements }),
          });
};

const toContent = (parts: readonly Prompt.ToolModelOutputPart[]): Effect.Effect<readonly ApiContentBlock[], never, HttpClient.HttpClient> =>
    parts.every((part) => part.type === 'text' || part.mediaType.startsWith('image/'))
        ? Effect.forEach(parts, (part) => (part.type === 'text' ? Effect.succeed<ApiContentBlock>({ type: 'text', text: part.text }) : Effect.map(toContentSource(part), (source): ApiContentBlock => ({ type: 'image', source }))), { concurrency: 'unbounded' }).pipe(
              Effect.tapError((error) => Effect.logWarning('picture of a tool result unread', Cause.fail(error))),
              Effect.orElseSucceed(Array.empty<ApiContentBlock>),
          )
        : Effect.succeed([]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dispatch };
