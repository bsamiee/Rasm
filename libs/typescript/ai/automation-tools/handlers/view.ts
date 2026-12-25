import { Instance } from '@rasm/macos-automation/application/instance';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import type { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import type { Handle } from '@rasm/mcp/handle';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, Duration, Effect, HashMap, Match, Number, Option, Predicate, Result, Stream, Struct, UndefinedOr } from 'effect';
import { McpSchema, type Tool } from 'effect/ai';
import type { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { ShownImages } from '#/shown-images';
import { Target } from '#/target';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Shown = Tool.Success<(typeof AutomationTools)['tools']['view']>;
interface Subject extends Partial<Pick<Shown, 'captures' | 'object'>> {
    readonly shots?: readonly { readonly snapshot: Instance; readonly source: Capture['source'] }[];
    readonly opened?: Effect.Effect<NonNullable<Shown['elements']>, Error, AutomationClient | InterfaceMaps | Handle>;
}

const { source: Source } = Capture.fields;

// --- [OPERATIONS] ----------------------------------------------------------------------

const windowSource = (number: number): Capture['source'] => Source.cases.windows.make({ numbers: [number] });
const isElementTarget = Predicate.or(Predicate.isNumber, Predicate.isString);
const addImage = (data: Uint8Array) => ToolCall.use(({ add }) => add(McpSchema.ImageContent.make({ data, mimeType: 'image/png' })));
const reportElapsed = (duration: Duration.Duration) => {
    const total = Duration.toSeconds(duration);
    return Stream.tick('1 second').pipe(
        Stream.take(Math.ceil(total)),
        ToolCall.progress((_, progress) => ({ progress, total, message: `recorded ${progress} of ${total} s` })),
        Stream.runDrain,
    );
};

// --- [SOURCES]

const presentedWindows = (state: Instance['state']) => Instance.windows(state).flatMap(({ presented, number }) => (presented ? [number] : []));
const frontWindows = (state: Instance['state']) => [...Option.toArray(Instance.frontWindow(state)).map(Struct.get('number')), ...Instance.windows(state).flatMap(({ presented, kind, number }) => (presented && kind === 'menu' ? [number] : []))];
const windowsOf = ({ application, watched }: ApplicationInterface, selectNumbers: (state: Instance['state']) => readonly number[]): Effect.Effect<Subject, AutomationError> => {
    const { state } = watched;
    const refuse = () => {
        const hasStatusItem = state._tag === 'running' && Option.exists(Option.flatMap(Option.fromUndefinedOr(state.statusItems), Result.getSuccess), Number.isGreaterThan(0));
        const values = Array.match(Instance.windows(state), { onEmpty: () => ['no window', ...(hasStatusItem ? ['a status item inspect lists'] : [])], onNonEmpty: Array.map(({ number, minimized }) => `window ${number} ${minimized ? 'minimized' : 'not presented'}`) });
        return AutomationError.of({ _tag: 'notOpen' }, application.name, { values });
    };
    return Option.liftPredicate(selectNumbers(state), Array.isReadonlyArrayNonEmpty).pipe(
        Option.map((numbers) => ({ shots: [{ snapshot: watched, source: Source.cases.windows.make({ numbers }) }] })),
        Effect.fromOption(refuse),
    );
};
const nodeSource = Effect.fnUntraced(function* (target: ApplicationInterface, at: number | string, node: Result.Result.Success<Effect.Success<ReturnType<ApplicationInterface['resolveOrRef']>>>) {
    const { state } = target.watched;
    const refusal = AutomationError.of(
        { _tag: 'notOpen' },
        Option.getOrElse(Option.firstSomeOf([node.uniquePath, node.path]), () => `${at}`),
    );
    const { element, containers } = yield* node.live ? Effect.succeed(node) : refusal;
    const container = Array.lastNonEmpty(containers);
    const frame = element._tag === 'option' ? undefined : element.frame;
    const isStatusItem = container.kind === 'statusItem';
    const isLinked = Option.exists(yield* target.current(), ({ sourcePaths }) => HashMap.has(sourcePaths, element.ref));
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
const elementSource = Effect.fnUntraced(function* (target: ApplicationInterface, at: number | string) {
    const isWindow = Predicate.isNumber(at) && Instance.windows(target.watched.state).some(({ number }) => number === at);
    const resolved = yield* isWindow ? Effect.succeed(Result.fail(at)) : target.resolveOrRef(at);
    return yield* Result.match(resolved, { onFailure: (ref) => Effect.succeed({ source: isWindow ? windowSource(ref) : Source.cases.element.make({ ref }) }), onSuccess: (node) => nodeSource(target, at, node) });
});

// --- [VIEWING]

const view = (render?: (application: ApplicationInterface['application'], id: string) => Effect.Effect<{ readonly image: Uint8Array; readonly title: string }, Error>) =>
    Effect.fnUntraced(function* ({ of = 'front', id, in: within, space, annotations = false, text = false, duration, keyFrameLimit, movie }: Tool.Parameters<(typeof AutomationTools)['tools']['view']>) {
        const [client, { longestSide, keyFrames }, { current, held, lease, hostState }] = yield* Effect.all([AutomationClient, AutomationTools.Limits, Target]);
        const target = yield* Effect.cached(current);
        const windows = (selectNumbers: Parameters<typeof windowsOf>[1]) => Effect.flatMap(target, (application) => windowsOf(application, selectNumbers));

        // --- [SUBJECTS]

        const screen = Effect.gen(function* () {
            yield* duration === undefined && !text ? Effect.void : McpSchema.InvalidParams.make({ message: 'of:"all" without a target takes no duration or text' });
            const { frames } = yield* client.screen({ longestSide: Option.some(longestSide) });
            yield* Effect.forEach(Array.getSuccesses(frames), ({ png }) => addImage(png), { discard: true });
            return { captures: [{ frames: frames.map(Result.map(Struct.omit(['png']))) }] };
        });
        const screenOrWindows = Effect.gen(function* () {
            return yield* Option.isSome(yield* held) ? windows(presentedWindows) : screen;
        });
        const document = Effect.gen(function* () {
            const named = yield* Effect.fromNullishOr(id);
            const showing = (yield* client.instances.get).rows.flatMap((snapshot) => {
                const numbers = Instance.windows(snapshot.state).flatMap((window) => (window.document === named ? [window.number] : []));
                return Array.isReadonlyArrayNonEmpty(numbers) ? [{ snapshot, source: Source.cases.windows.make({ numbers }) }] : [];
            });
            const shots = yield* Effect.fromOption(Option.liftPredicate(showing, Array.isReadonlyArrayNonEmpty), () => AutomationError.of({ _tag: 'notOpen' }, named));
            yield* lease(shots.map(({ snapshot: { instance } }) => ({ _tag: 'using', instance })));
            return { shots };
        });
        const object = Effect.gen(function* () {
            const [{ application }, named] = yield* Effect.all([target, Effect.fromNullishOr(id)]);
            const { image, title } = yield* render?.(application, named) ?? AutomationToolsError.of({ _tag: 'Unsupported', capability: 'renderer' }, `${application.name} object ${named}`);
            const { png, ...size } = yield* client.scale({ image, longestSide });
            yield* addImage(png);
            return { object: { title, ...size } };
        });
        const element = Effect.fnUntraced(function* (at: number | string) {
            const application = yield* target;
            const { source, ...menus } = yield* elementSource(application, at);
            return { shots: [{ snapshot: application.watched, source }], ...menus };
        });
        const rectangle = Effect.fnUntraced(function* ([x, y, wide, high]: readonly [x: number, y: number, width: number, height: number]) {
            const application = yield* target;
            const toScreenPoint = yield* application.screenPointOf({ state: application.watched.state, within, space });
            const [origin, corner] = yield* Effect.fromResult(Result.all([toScreenPoint([x, y]), toScreenPoint([x + wide, y + high], Number.isLessThanOrEqualTo)]));
            const source = Source.cases.region.make({ frame: [origin.at, [corner.at[0] - origin.at[0], corner.at[1] - origin.at[1]]], ...origin.window.pipe(Option.bindTo('window'), Option.getOrUndefined) });
            return { shots: [{ snapshot: application.watched, source }] };
        });

        // --- [CAPTURES]

        const labels = yield* annotations
            ? target.pipe(
                  Effect.flatMap((application) => application.read()),
                  Effect.map(({ nodes }) => nodes.flatMap(({ element: control }) => (control._tag === 'control' && control.frame !== undefined ? [{ frame: control.frame, label: `${control.ref}` }] : []))),
              )
            : Effect.succeed([]);
        const subject: Subject = yield* Match.value(of).pipe(
            Match.when('front', () => windows(frontWindows)),
            Match.when('all', () => screenOrWindows),
            Match.when('document', () => document),
            Match.when('object', () => object),
            Match.when(isElementTarget, element),
            Match.orElse(rectangle),
        );
        const { shots = [], captures = [], opened = Effect.succeed([]), ...drawn } = subject;
        yield* Effect.forkScoped(duration === undefined ? Effect.void : reportElapsed(duration));
        const captured = yield* Effect.forEach(
            shots,
            Effect.fnUntraced(function* ({ snapshot: { instance, state: before }, source }, index) {
                const recorded = UndefinedOr.map(movie, (url) => ({ movie: ShownImages.movieUrl(url, index) }));
                const mode: Capture['mode'] = duration === undefined ? { _tag: 'still', annotations: labels, text } : { _tag: 'recording', keyFrameLimit: keyFrameLimit ?? keyFrames, duration, ...recorded };
                const { frames, ...outcome } = yield* client.capture({ instance, source, longestSide: Option.some(longestSide), mode });
                const state = Option.match((yield* client.instances.get).get(instance), { onNone: () => before, onSome: Struct.get('state') });
                return { instance, frames: yield* ShownImages.show(source, frames, { instance, state, before }), ...outcome, ...recorded };
            }),
            { concurrency: 'unbounded' },
        );
        return { captures: [...captures, ...captured], elements: yield* opened, ...drawn, ...(yield* hostState(captured.map(Struct.get('instance')))) } satisfies Shown;
    }, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { view };
