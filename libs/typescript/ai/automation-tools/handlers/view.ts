import { Instance } from '@rasm/macos-automation/application/instance';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import type { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { InterfaceQuery } from '@rasm/macos-automation/interface/query';
import type { Handle } from '@rasm/mcp/handle';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, Clock, Duration, Effect, HashMap, Match, Number, Option, type Predicate, Record, Result, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { McpSchema, type Tool } from 'effect/ai';
import { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { ShownImages } from '#/shown-images';
import { Target } from '#/target';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Shown = Tool.Success<(typeof AutomationTools)['tools']['view']>;
interface Subject extends Partial<Pick<Shown, 'captures' | 'elements' | 'object'>> {
    readonly shots?: readonly {
        readonly snapshot: Instance;
        readonly source: Capture['source'];
        readonly documentUrl?: string;
        readonly attachment: Result.Result<Pick<ApplicationInterface, 'watch' | 'opening'>, typeof AutomationError.Thrown.Type>;
        readonly outline: Effect.Effect<InterfaceOutline, Error, AutomationClient | InterfaceMaps | Handle>;
    }[];
    readonly opened?: Effect.Effect<NonNullable<Shown['elements']>, Error, AutomationClient | InterfaceMaps | Handle>;
}

const { source: Source } = Capture.fields;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isReference = Schema.is(InterfaceQuery.ElementReference);
const windowSource = (number: number): Capture['source'] => Source.cases.windows.make({ numbers: [number] });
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
const shotOf = (target: ApplicationInterface, source: Capture['source']) => ({ snapshot: target.watched, source, attachment: Result.succeed(target), outline: target.read() });
const windowsOf = (target: ApplicationInterface, selectNumbers: (state: Instance['state']) => readonly number[]): Effect.Effect<Subject, AutomationError> => {
    const { state } = target.watched;
    const refuse = () => {
        const values = Array.match(Instance.windows(state), { onEmpty: () => ['no window', ...(Target.hasStatusItem(state) ? ['a status item inspect lists'] : [])], onNonEmpty: Array.map(({ number, minimized }) => `window ${number} ${minimized ? 'minimized' : 'not presented'}`) });
        return AutomationError.of({ _tag: 'notOpen' }, target.application.name, { values });
    };
    return Option.liftPredicate(selectNumbers(state), Array.isReadonlyArrayNonEmpty).pipe(
        Option.map((numbers) => ({ shots: [shotOf(target, Source.cases.windows.make({ numbers }))] })),
        Effect.fromOption(refuse),
    );
};
const nodeSource = Effect.fnUntraced(function* (target: ApplicationInterface, address: number | string, node: ReturnType<InterfaceOutline['find']>[number]) {
    const { state } = target.watched;
    const refusal = AutomationError.of(
        { _tag: 'notOpen' },
        Option.getOrElse(node.path, () => `${address}`),
    );
    const { element, containers } = yield* node.live ? Effect.succeed(node) : refusal;
    const container = Array.lastNonEmpty(containers);
    const frame = element._tag === 'option' ? undefined : element.frame;
    const isStatusItem = container.kind === 'statusItem';
    const isLinked = Option.exists(yield* target.current(), ({ sourcePaths }) => HashMap.has(sourcePaths, element.ref));
    const isOutOfView = element._tag === 'control' && frame === undefined && container.frame !== undefined;
    const source = Option.map(
        Array.findFirst(Instance.windows(state), (each) => element._tag === 'container' && each.container === element.ref),
        ({ number }) => windowSource(number),
    ).pipe(
        Option.orElse(() => (isStatusItem || isLinked ? Option.none() : Option.some(Source.cases.element.make({ ref: element.ref })))),
        Option.orElse(() => Option.map(Option.fromUndefinedOr(frame), (region) => Source.cases.region.make({ frame: region }))),
        Option.orElse(() => Option.map(Option.firstSomeOf([Option.fromUndefinedOr(container.window), Option.map(Instance.frontWindow(state), Struct.get('number'))]), windowSource)),
    );
    const opened = element._tag === 'control' && element.opens !== undefined && !isStatusItem ? target.read({ _tag: 'menu', ref: element.ref }).pipe(Effect.map(({ tree }) => Array.take(tree.elements, 1))) : Effect.succeed([]);
    return { source: yield* isOutOfView ? refusal : Effect.fromOption(source, () => refusal), elements: containers.filter(({ kind }) => kind === 'menu'), opened };
});
const elementSource = Effect.fnUntraced(function* (target: ApplicationInterface, given: Parameters<ApplicationInterface['address']>[0]) {
    const selected = yield* target.address(given, target.watched);
    const address = 'window' in selected ? selected.window : selected.element;
    const resolved = yield* 'window' in selected ? Effect.succeed(Result.fail(selected.window)) : target.resolveOrRef(selected.element);
    return yield* Result.match(resolved, { onFailure: (ref) => Effect.succeed({ source: 'window' in selected ? windowSource(ref) : Source.cases.element.make({ ref }) }), onSuccess: (node) => nodeSource(target, address, node) });
});

// --- [VIEWING]

const view = (render?: (target: ApplicationInterface, id: string) => Effect.Effect<{ readonly image: Uint8Array; readonly title: string }, Error>) =>
    Effect.fnUntraced(function* ({ of = 'front', id, in: container, space, annotations = false, text = false, duration, keyFrameLimit, movie }: Tool.Parameters<(typeof AutomationTools)['tools']['view']>) {
        const [client, { longestSide, keyFrames }, { current, currentOption, lease, hostState }] = yield* Effect.all([AutomationClient, AutomationTools.Limits, Target]);
        const target = yield* Effect.cached(current);
        const windows = (selectNumbers: Parameters<typeof windowsOf>[1]) => Effect.flatMap(target, (application) => windowsOf(application, selectNumbers));

        // --- [SUBJECTS]

        const screen = Effect.gen(function* () {
            yield* duration === undefined && !text && !annotations ? Effect.void : McpSchema.InvalidParams.make({ message: 'of:"all" without a target takes no annotations, duration or text' });
            const { frames, ...outcome } = yield* client.screen({ longestSide: Option.some(longestSide) });
            yield* Effect.forEach(Array.getSuccesses(frames), ({ png }) => ShownImages.add(png), { discard: true });
            return { captures: [{ ...outcome, frames: frames.map(Result.map(Struct.omit(['png']))) }] };
        });
        const screenOrWindows = Effect.gen(function* () {
            return yield* Option.isSome(yield* currentOption) ? windows(presentedWindows) : screen;
        });
        const document = Effect.gen(function* () {
            const documentUrl = yield* Effect.fromNullishOr(id);
            const showing = (yield* client.instances.get).entries.flatMap((snapshot) => {
                const numbers = Instance.windows(snapshot.state).flatMap((window) => (window.document === documentUrl ? [window.number] : []));
                return Array.isReadonlyArrayNonEmpty(numbers) ? [{ snapshot, source: Source.cases.windows.make({ numbers }) }] : [];
            });
            const shots = yield* Effect.fromOption(Option.liftPredicate(showing, Array.isReadonlyArrayNonEmpty), () => AutomationError.of({ _tag: 'notOpen' }, documentUrl));
            yield* lease(shots.map(({ snapshot: { instance } }) => ({ _tag: 'using', instance })));
            const attach = ({ snapshot, source }: (typeof shots)[number]) => {
                const { instance } = snapshot;
                const outline = Effect.map(client.interface({ instance, scope: { _tag: 'application' } }), (tree) => InterfaceOutline.make({ instance, tree }));
                return Effect.map(AutomationError.toResult(client.watch({ instance, mode: 'active' })), (attachment) => ({ snapshot, source, documentUrl, attachment, outline }));
            };
            return { shots: yield* Effect.forEach(shots, attach, { concurrency: 'unbounded' }) };
        });
        const object = Effect.gen(function* () {
            const [application, objectId] = yield* Effect.all([target, Effect.fromNullishOr(id)]);
            const { image, title } = yield* render?.(application, objectId) ?? AutomationToolsError.of({ _tag: 'Unsupported', capability: 'renderer' }, `${application.application.name} object ${objectId}`);
            const { png, ...size } = yield* client.scale({ image, longestSide });
            yield* ShownImages.add(png);
            return { object: { title, ...size } };
        });
        const element = Effect.fnUntraced(function* (address: typeof InterfaceQuery.ElementReference.Type | Parameters<typeof elementSource>[1]) {
            const application = yield* target;
            const { source, ...menus } = yield* isReference(address) ? Effect.succeed({ source: Source.cases.element.make({ ref: address }) }) : elementSource(application, address);
            return { shots: [shotOf(application, source)], ...menus };
        });
        const rectangle = Effect.fnUntraced(function* ([x, y, wide, high]: Predicate.Refinement.Out<typeof AutomationTools.isRectangle>) {
            const application = yield* target;
            const toScreenPoint = yield* application.screenPointOf({ state: application.watched.state, container, space });
            const [origin, corner] = yield* Effect.fromResult(Result.all([toScreenPoint([x, y]), toScreenPoint([x + wide, y + high], Number.isLessThanOrEqualTo)]));
            const source = Source.cases.region.make({ frame: [origin.point, [corner.point[0] - origin.point[0], corner.point[1] - origin.point[1]]], ...origin.window.pipe(Option.bindTo('window'), Option.getOrUndefined) });
            return { shots: [shotOf(application, source)] };
        });

        // --- [CAPTURES]

        const subject: Subject = yield* Match.value(of).pipe(
            Match.when('front', () => windows(frontWindows)),
            Match.when('all', () => screenOrWindows),
            Match.when('document', () => document),
            Match.when('object', () => object),
            Match.when(AutomationTools.isRectangle, rectangle),
            Match.orElse(element),
        );
        const { shots = [], captures = [], elements = [], opened = Effect.succeed([]), ...drawn } = subject;
        yield* duration === undefined ? Effect.void : Effect.forkScoped(reportElapsed(duration));
        const captured = yield* Effect.forEach(
            shots,
            Effect.fnUntraced(function* ({ snapshot: { instance, state }, source, documentUrl, attachment, outline }, index) {
                const recorded = UndefinedOr.map(movie, (url) => ({ movie: ShownImages.movieUrl(url, index) }));
                const read = yield* annotations && Result.isSuccess(attachment) ? Effect.map(AutomationError.toResult(outline), Result.map(Option.some)) : Effect.succeed(Result.succeed(Option.none<InterfaceOutline>()));
                const annotated = read.pipe(Result.getSuccess, Option.flatten);
                const labels = Option.toArray(annotated).flatMap(({ nodes }) =>
                    nodes.flatMap((node) => {
                        const { element: control } = node;
                        return control._tag === 'control' && control.frame !== undefined ? [{ frame: control.frame, label: `${control.ref}`, ref: control.ref, ...UndefinedOr.map(InterfaceOutline.windowOf(node), (window) => ({ window })) }] : [];
                    }),
                );
                const requested = yield* Clock.currentTimeNanos;
                const mode: Capture['mode'] = duration === undefined ? { _tag: 'still', annotations: labels.map(Struct.omit(['ref'])), text } : { _tag: 'recording', keyFrameLimit: keyFrameLimit ?? keyFrames, duration, ...recorded };
                const capture = client.capture({ instance, source, longestSide: Option.some(longestSide), mode });
                const { frames, ...outcome } = yield* shots.length === 1 ? capture : capture.pipe(Effect.orElseSucceed((failure): typeof Capture.Outcome.Type => ({ frames: [Result.fail(AutomationError.classify(failure))] })));
                const drawnRefs = Array.getSuccesses(frames).flatMap(({ windows: numbers, frame }) => labels.filter(({ window, frame: labeled }) => (window === undefined || numbers.includes(window)) && InterfaceElement.intersects(frame, labeled)).map(Struct.get('ref')));
                yield* ApplicationInterface.issue({ instance, ref: drawnRefs }, Record.getSomes({ read: annotated }));
                const attached = Option.getOrUndefined(Result.getSuccess(attachment));
                return { instance, shot: { source, documentUrl, frames, watch: Option.fromUndefinedOr(attached?.watch), opening: attached?.opening, requested, before: state }, unreadable: Array.getFailures([attachment, read]), outcome: { ...outcome, ...(frames.some(Result.isSuccess) && recorded) } };
            }),
            { concurrency: 'unbounded' },
        );
        const shown = yield* Effect.forEach(captured, ({ instance, shot, outcome }) => Effect.map(ShownImages.show(instance, { ...shot, after: Option.getOrUndefined(client.listed(instance))?.state }), (frames) => ({ instance, frames, ...outcome })));
        const menus = yield* AutomationError.toResult(opened);
        return { captures: [...captures, ...shown], elements: [...elements, ...Result.getOrElse(menus, () => [])], unreadable: [...captured.flatMap(Struct.get('unreadable')), ...Array.getFailures([menus])], ...drawn, ...(yield* hostState(shown.map(Struct.get('instance')))) } satisfies Shown;
    }, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { view };
