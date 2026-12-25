import { Instance } from '@rasm/macos-automation/application/instance';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, Effect, HashMap, Match, Number, Option, Predicate, Result, Struct, UndefinedOr } from 'effect';
import { McpSchema, type Tool } from 'effect/ai';
import type { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { ShownImages } from '#/shown-images';
import { Target } from '#/target';
import type { AutomationTools } from '#/tools';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { source: Source } = Capture.fields;
const windowSource = (number: number): Capture['source'] => Source.cases.windows.make({ numbers: [number] });
const isElementTarget = Predicate.or(Predicate.isNumber, Predicate.isString);
const addImage = (data: Uint8Array) => ToolCall.use(({ add }) => add(McpSchema.ImageContent.make({ data, mimeType: 'image/png' })));

const windowsUnder = Effect.fnUntraced(function* ({ application, live: { state } }: ApplicationInterface, pick: (state: Instance['state']) => readonly number[]) {
    const numbers = yield* Effect.fromOption(Option.liftPredicate(pick(state), Array.isReadonlyArrayNonEmpty), () => {
        const hasStatusItem = state._tag === 'running' && Option.exists(Option.flatMap(Option.fromUndefinedOr(state.statusItems), Result.getSuccess), Number.isGreaterThan(0));
        const values = Array.match(Instance.windows(state), { onEmpty: () => ['no window', ...(hasStatusItem ? ['a status item inspect lists'] : [])], onNonEmpty: Array.map(({ number, minimized }) => `window ${number} ${minimized ? 'minimized' : 'not presented'}`) });
        return AutomationError.of({ _tag: 'notOpen' }, application.name, { values });
    });
    return Source.cases.windows.make({ numbers });
});

const nodeSource = Effect.fnUntraced(function* (target: ApplicationInterface, at: number | string, node: Result.Result.Success<Effect.Success<ReturnType<ApplicationInterface['resolveOrRef']>>>) {
    const { state } = target.live;
    const refusal = AutomationError.of(
        { _tag: 'notOpen' },
        Option.getOrElse(Option.firstSomeOf([node.uniquePath, node.path]), () => `${at}`),
    );
    const { element, containers } = yield* node.live ? Effect.succeed(node) : refusal;
    const container = Array.lastNonEmpty(containers);
    const frame = element._tag === 'option' ? undefined : element.frame;
    const isStatusItem = container.kind === 'statusItem';
    const isLinked = Option.exists(yield* target.last(), ({ sourcePaths }) => HashMap.has(sourcePaths, element.ref));
    const isOutOfView = element._tag === 'control' && frame === undefined && container.frame !== undefined;
    const source = Option.map(
        Array.findFirst(Instance.windows(state), (each) => each.container === element.ref),
        ({ number }) => windowSource(number),
    ).pipe(
        Option.orElse(() => (isStatusItem || isLinked ? Option.none() : Option.some(Source.cases.element.make({ ref: element.ref })))),
        Option.orElse(() => Option.map(Option.fromUndefinedOr(frame), (region) => Source.cases.region.make({ frame: region }))),
        Option.orElse(() => Option.map(Option.firstSomeOf([Option.fromUndefinedOr(container.window), Option.map(Instance.frontWindow(state), Struct.get('number'))]), windowSource)),
    );
    const opened = element._tag === 'control' && element.opens !== undefined && !isStatusItem ? target.read({ _tag: 'menu', ref: element.ref }).pipe(Effect.map(({ tree }) => Array.take(tree.elements, 1))) : Effect.succeed([]);
    return { source: yield* isOutOfView ? refusal : Effect.fromOption(source, () => refusal), opened: Effect.map(opened, (menus) => [...containers.filter(({ kind }) => kind === 'menu'), ...menus]) };
});

const view = (render?: (application: ApplicationInterface['application'], id: string) => Effect.Effect<{ readonly image: Uint8Array; readonly title: string }, Error>) =>
    Effect.fnUntraced(function* ({ of = 'front', id, in: within, space, annotations = false, text = false, duration, frames, into }: Tool.Parameters<(typeof AutomationTools)['tools']['view']>) {
        const [client, longestSide, { current, held: targeted, lease, condition }] = yield* Effect.all([AutomationClient, ShownImages.LongestSide, Target]);
        const target = yield* Effect.cached(current);
        const labels = yield* annotations && of !== 'document' && of !== 'object'
            ? target.pipe(
                  Effect.flatMap((held) => held.read()),
                  Effect.map(({ nodes }) => nodes.flatMap(({ element }) => (element._tag === 'control' && element.frame !== undefined ? [{ frame: element.frame, label: `${element.ref}` }] : []))),
              )
            : Effect.succeed([]);
        const capture = Effect.fnUntraced(function* (snapshot: Instance, source: Capture['source'], index: number = 0) {
            const { instance } = snapshot;
            const mode: Capture['mode'] = duration === undefined ? { _tag: 'still', annotations: labels, text } : { _tag: 'recording', keyFrameLimit: frames, duration, ...UndefinedOr.map(into, (movie) => ({ movie: ShownImages.movie(movie, index) })) };
            const { frames: taken, ...outcome } = yield* client.capture({ instance, source, longestSide: Option.some(longestSide), mode });
            const { state } = Option.getOrElse((yield* client.instances.get).get(instance), () => snapshot);
            const images = yield* ShownImages.show(source, Array.getSuccesses(taken), { instance, state, before: snapshot.state });
            return { instance, frames: taken.map(Result.map((frame) => images.get(frame) ?? Struct.omit(frame, ['png']))), ...outcome, ...(mode._tag === 'recording' && Struct.pick(mode, ['movie'])) };
        });
        const captureTarget = (source: (held: ApplicationInterface) => ReturnType<typeof windowsUnder>) => Effect.flatMap(target, (held) => Effect.flatMap(source(held), (from) => Effect.map(capture(held.live, from), Array.of)));

        // --- [SUBJECTS]

        const screen = Effect.gen(function* () {
            yield* duration === undefined && !text ? Effect.void : McpSchema.InvalidParams.make({ message: 'of:"all" without a target takes no duration or text' });
            const { frames: taken } = yield* client.screen({ longestSide: Option.some(longestSide) });
            yield* Effect.forEach(Array.getSuccesses(taken), ({ png }) => addImage(png), { discard: true });
            return [{ frames: taken.map(Result.map(Struct.omit(['png']))) }];
        });
        const everything = Effect.gen(function* () {
            return yield* Option.isSome(yield* targeted) ? captureTarget((each) => windowsUnder(each, (state) => Instance.windows(state).flatMap(({ presented, number }) => (presented ? [number] : [])))) : screen;
        });
        const document = Effect.gen(function* () {
            const named = yield* Effect.fromNullishOr(id);
            const showing = (yield* client.instances.get).rows.flatMap((each) => {
                const numbers = Instance.windows(each.state).flatMap((window) => (window.document === named ? [window.number] : []));
                return Array.isReadonlyArrayNonEmpty(numbers) ? [{ each, source: Source.cases.windows.make({ numbers }) }] : [];
            });
            const open = yield* Effect.fromOption(Option.liftPredicate(showing, Array.isReadonlyArrayNonEmpty), () => AutomationError.of({ _tag: 'notOpen' }, named));
            yield* lease(open.map(({ each: { instance } }) => Target.InstanceLease.cases.using.make({ instance })));
            return yield* Effect.forEach(open, ({ each, source }, index) => capture(each, source, index), { concurrency: 'unbounded' });
        });
        const object = Effect.gen(function* () {
            const [{ application }, named] = yield* Effect.all([target, Effect.fromNullishOr(id)]);
            const { image, title } = yield* render?.(application, named) ?? AutomationToolsError.of({ _tag: 'Unsupported', capability: 'renderer' }, `${application.name} object ${named}`);
            const { png, ...size } = yield* client.scale({ image, longestSide });
            yield* addImage(png);
            return { title, ...size };
        });
        const element = Effect.fnUntraced(function* (at: number | string) {
            const held = yield* target;
            const window = Array.findFirst(Instance.windows(held.live.state), ({ number }) => number === at);
            const { source, opened } = yield* Option.match(window, {
                onSome: ({ number }) => Effect.succeed({ source: windowSource(number), opened: Effect.succeed([]) }),
                onNone: () => Effect.flatMap(held.resolveOrRef(at), Result.match({ onFailure: (ref) => Effect.succeed({ source: Source.cases.element.make({ ref }), opened: Effect.succeed([]) }), onSuccess: (node) => nodeSource(held, at, node) })),
            });
            return { captures: [yield* capture(held.live, source)], elements: yield* opened };
        });
        const rectangle = Effect.fnUntraced(function* ([x, y, wide, high]: readonly [x: number, y: number, width: number, height: number]) {
            const held = yield* target;
            const toScreenPoint = yield* held.screenPointOf({ state: held.live.state, within, space });
            const [origin, corner] = yield* Effect.fromResult(Result.all([toScreenPoint([x, y]), toScreenPoint([x + wide, y + high], Number.isLessThanOrEqualTo)]));
            return yield* capture(held.live, Source.cases.region.make({ frame: [origin.at, [corner.at[0] - origin.at[0], corner.at[1] - origin.at[1]]], ...origin.window.pipe(Option.bindTo('window'), Option.getOrUndefined) }));
        });

        const captured: Tool.Success<(typeof AutomationTools)['tools']['view']> = yield* Match.value(of).pipe(
            Match.when('front', () =>
                Effect.map(
                    captureTarget((held) => windowsUnder(held, (state) => [...Option.toArray(Instance.frontWindow(state)).map(Struct.get('number')), ...Instance.windows(state).flatMap(({ presented, kind, number }) => (presented && kind === 'menu' ? [number] : []))])),
                    (captures) => ({ captures }),
                ),
            ),
            Match.when('all', () => Effect.map(everything, (captures) => ({ captures }))),
            Match.when('document', () => Effect.map(document, (captures) => ({ captures }))),
            Match.when('object', () => Effect.map(object, (drawn) => ({ captures: [], object: drawn }))),
            Match.when(isElementTarget, element),
            Match.orElse((area: readonly [number, number, number, number]) => Effect.map(rectangle(area), (shown) => ({ captures: [shown] }))),
        );
        return { ...captured, ...(yield* condition(Array.flatMapNullishOr(captured.captures, ({ instance }) => instance))) };
    }, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { view };
