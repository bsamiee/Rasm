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
import { Array, Duration, Effect, HashMap, Match, Number, Option, type Predicate, Result, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { McpSchema, type Tool } from 'effect/ai';
import { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { references } from '#/references';
import { ShownImages } from '#/shown-images';
import { Target } from '#/target';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Shown = Tool.Success<(typeof AutomationTools)['tools']['view']>;

interface Subject extends Partial<Pick<Shown, 'captures' | 'elements' | 'object'>> {
    readonly shots?: readonly (ReturnType<typeof shotOf> | { readonly snapshot: Instance; readonly source: Capture['source']; readonly documentUrl: string; readonly connection: number })[];
    readonly opened?: Effect.Effect<NonNullable<Shown['elements']>, Error, AutomationClient | InterfaceMaps | Handle>;
}

const { source: Source } = Capture.fields;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SOURCES]

const windowSource = (number: number): Capture['source'] => Source.cases.windows.make({ numbers: [number] });
const presentedWindows = (state: Instance['state']) => Instance.windows(state).flatMap(({ presented, number }) => (presented ? [number] : []));
const frontWindows = (state: Instance['state']) => [...Option.toArray(Instance.frontWindow(state)).map(Struct.get('number')), ...Instance.windows(state).flatMap(({ presented, kind, number }) => (presented && kind === 'menu' ? [number] : []))];
const shotOf = (target: ApplicationInterface, source: Capture['source']) => ({ snapshot: target.watched, source, target });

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

// --- [EXECUTION]

const isReference = Schema.is(InterfaceQuery.ElementReference);

const reportElapsed = (duration: Duration.Duration) => {
    const total = Duration.toSeconds(duration);
    return Stream.tick('1 second').pipe(
        Stream.take(Math.ceil(total)),
        ToolCall.progress((_, progress) => ({ progress, total, message: `recorded ${progress} of ${total} s` })),
        Stream.runDrain,
    );
};

const view = (render?: (target: ApplicationInterface, id: string) => Effect.Effect<{ readonly image: Uint8Array; readonly title: string }, Error>) =>
    Effect.fnUntraced(function* ({ of = 'front', id, in: container, space, annotations = false, names = false, text = false, duration, keyFrameLimit, movie }: Tool.Parameters<(typeof AutomationTools)['tools']['view']>) {
        const [client, { longestSide, keyFrames }, { current, currentOption, lease, watch, hostState }] = yield* Effect.all([AutomationClient, AutomationTools.Limits, Target]);
        const target = yield* Effect.cached(current);
        const windows = (selectNumbers: Parameters<typeof windowsOf>[1]) => Effect.flatMap(target, (application) => windowsOf(application, selectNumbers));
        const screen = Effect.gen(function* () {
            yield* duration === undefined && !text && annotations === false && names === false ? Effect.void : McpSchema.InvalidParams.make({ message: 'of:"all" without a target takes no annotations, duration, names or text' });
            const { frames, ...outcome } = yield* client.screen({ longestSide: Option.some(longestSide) });
            yield* Effect.forEach(Array.getSuccesses(frames), ({ png }) => ShownImages.add(png), { discard: true });
            return { captures: [{ ...outcome, frames: frames.map(Result.map(Struct.omit(['png']))) }] };
        });
        const screenOrWindows = Effect.gen(function* () {
            return yield* Option.isSome(yield* currentOption) ? windows(presentedWindows) : screen;
        });
        const document = Effect.gen(function* () {
            const { connection } = client;
            const documentUrl = yield* Effect.fromNullishOr(id);
            const showing = (yield* client.instances.get).entries.flatMap((snapshot) => {
                const numbers = Instance.windows(snapshot.state).flatMap((window) => (window.document === documentUrl ? [window.number] : []));
                return Array.isReadonlyArrayNonEmpty(numbers) ? [{ snapshot, source: Source.cases.windows.make({ numbers }), documentUrl, connection }] : [];
            });
            const shots = yield* Effect.fromOption(Option.liftPredicate(showing, Array.isReadonlyArrayNonEmpty), () => AutomationError.of({ _tag: 'notOpen' }, documentUrl));
            yield* lease(shots.map(({ snapshot: { instance } }) => ({ _tag: 'using', instance })));
            return { shots };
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
            Effect.fnUntraced(function* (shot, index) {
                const {
                    snapshot: { instance, state },
                    source,
                } = shot;
                const documentUrl = 'documentUrl' in shot ? shot.documentUrl : undefined;
                const attachment = yield* 'target' in shot
                    ? Effect.succeed(Result.succeed(shot.target.association))
                    : watch(instance, shot.connection).pipe(
                          Effect.map(({ connection, watch: local, watched }) => ({ connection, watch: local, referenceScope: watched.referenceScope })),
                          AutomationError.toResult,
                      );
                const association = Result.getSuccess(attachment);
                const recorded = UndefinedOr.map(movie, (url) => ({ movie: ShownImages.movieUrl(url, index) }));
                const outline = 'target' in shot ? shot.target.read() : Effect.map(client.interface({ instance, scope: { _tag: 'application' } }), (tree) => InterfaceOutline.make({ instance, tree, ...Option.getOrUndefined(association) }));
                const read = yield* AutomationError.toResult(annotations !== false && Option.isSome(association) ? outline : Effect.undefined);
                const requested = yield* ShownImages.reserve;
                yield* 'target' in shot ? shot.target.ensureAttached : Effect.void;
                const currentWatch = Option.filter(association, (held) => Option.contains(client.watchId(instance), held));
                const annotated = Option.isSome(currentWatch) ? Result.getOrUndefined(read) : undefined;
                const labels =
                    annotated?.nodes.flatMap((node) => {
                        const { element: control } = node;
                        return control._tag === 'control' && control.frame !== undefined && !HashMap.has(annotated.staleNodes, control.ref) ? [{ frame: control.frame, label: `${control.ref}`, ref: control.ref, ...UndefinedOr.map(InterfaceOutline.windowOf(node), (window) => ({ window })) }] : [];
                    }) ?? [];
                const mode: Capture['mode'] =
                    duration === undefined
                        ? { _tag: 'still', annotations: labels.map(Struct.omit(['ref'])), text, ...(typeof annotations === 'object' && { annotationStyle: annotations }), ...(names !== false && { names: true }), ...(typeof names === 'object' && { labelPolicy: names }) }
                        : { _tag: 'recording', keyFrameLimit: keyFrameLimit ?? keyFrames, duration, ...recorded };
                const capture = client.capture({ instance, source, longestSide: Option.some(longestSide), mode });
                const { frames, ...outcome } = yield* shots.length === 1 ? capture : capture.pipe(Effect.orElseSucceed((failure): typeof Capture.Outcome.Type => ({ frames: [Result.fail(AutomationError.classify(failure))] })));
                const after = Option.getOrUndefined(Option.flatMap(client.instances.latest, (rows) => rows.get(instance)))?.state;
                const images = Array.getSuccesses(frames);
                const refs = images.flatMap((image) => [...labels.flatMap(({ window, frame, ref }) => ((window === undefined || image.windows.includes(window)) && InterfaceElement.intersects(image.frame, frame) ? [ref] : [])), ...references.image(image)]);
                yield* Option.match(currentWatch, { onNone: () => Effect.void, onSome: (value) => ApplicationInterface.issue(instance, refs, { target: 'target' in shot ? shot.target : { association: value }, read: annotated }) });
                const opening = 'target' in shot ? shot.target.opening : undefined;
                return { instance, shot: { source, documentUrl, frames, watch: currentWatch, opening, requested, before: state, after }, unreadable: Array.getFailures([attachment, read]), outcome: { ...outcome, ...(images.length > 0 && recorded) } };
            }),
            { concurrency: 'unbounded' },
        );
        const shown = yield* Effect.forEach(captured, ({ instance, shot, outcome }) => Effect.map(ShownImages.show(instance, shot), (frames) => ({ instance, frames, ...outcome })));
        const menus = yield* AutomationError.toResult(captured.some(({ shot }) => shot.frames.some(Result.isSuccess)) ? opened : Effect.succeed([]));
        const displayed = [...elements, ...Result.getOrElse(menus, () => [])];
        yield* Array.isReadonlyArrayNonEmpty(displayed) ? Effect.flatMap(target, (selected) => ApplicationInterface.issue(selected.watched.instance, displayed.flatMap(references.element), { target: selected })) : Effect.void;
        return { captures: [...captures, ...shown], elements: displayed, unreadable: [...captured.flatMap(Struct.get('unreadable')), ...Array.getFailures([menus])], ...drawn, ...(yield* hostState(shown.map(Struct.get('instance')))) } satisfies Shown;
    }, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { view };
