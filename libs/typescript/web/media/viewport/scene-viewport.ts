import type { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { Pacing } from '@rasm/web-effects/pacing';
import { Move } from '@rasm/web-interaction/pointer/move';
import { SynchronousStream } from '@rasm/web-interaction/synchronous-stream';
import { PanZoom } from '@rasm/web-motion/gestures/pan-zoom';
import { Momentum } from '@rasm/web-motion/momentum';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { MotionToken } from '@rasm/web-motion/token';
import { Transition } from '@rasm/web-motion/transition';
import { Icon } from '@rasm/web-ui/display/icon';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Array, Cause, Effect, Equal, Function, MutableRef, Number, Option, Predicate, Queue, Record, Schema, ScopedRef, Stream, Struct, UndefinedOr } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html, HtmlKeyboard, HtmlMount, HtmlSubscription } from 'effect/ui/html';
import { Maximize, Minus, Plus, RotateCcw, RotateCw } from 'lucide';
import type { Node, Scene, WebGPURenderer } from 'three/webgpu';
import { WebMediaError } from '#/errors';
import { LoadState } from '#/view/load-state';
import { Picture } from '#/view/picture';
import { SurfaceStyle } from '#/viewport/surface-style';

// --- [VALUES] --------------------------------------------------------------------------

const TURN = 2 * Math.PI;

const DEPTH_BITS = 24;

const createViewDescription =
    (sides: readonly string[], heights: readonly (string | undefined)[]) =>
    ({ side, height, scale }: { readonly side: number; readonly height: number; readonly scale: number }, format: Format) =>
        format.list([sides[side], heights[height], format.number(scale, { style: 'percent' })].filter(Predicate.isString), { type: 'unit' });

const localization = translate(
    'en',
    {
        view: 'View',
        left: 'Turn left',
        right: 'Turn right',
        zoomIn: 'Zoom in',
        zoomOut: 'Zoom out',
        first: 'First view',
        viewDescription: createViewDescription(['front', 'front left', 'left side', 'back left', 'back', 'back right', 'right side', 'front right'], ['from below', 'from slightly below', undefined, 'from slightly above', 'from above']),
    },
    {
        fa: { view: 'نما', left: 'چرخش به چپ', right: 'چرخش به راست', zoomIn: 'بزرگ‌نمایی', zoomOut: 'کوچک‌نمایی', first: 'نمای نخست', viewDescription: createViewDescription(['جلو', 'جلو چپ', 'سمت چپ', 'پشت چپ', 'پشت', 'پشت راست', 'سمت راست', 'جلو راست'], ['از زیر', 'کمی از پایین', undefined, 'کمی از بالا', 'از بالا']) },
        ar: {
            view: 'العرض',
            left: 'تدوير إلى اليسار',
            right: 'تدوير إلى اليمين',
            zoomIn: 'تكبير',
            zoomOut: 'تصغير',
            first: 'العرض الأول',
            viewDescription: createViewDescription(['الأمام', 'الأمام الأيسر', 'الجانب الأيسر', 'الخلف الأيسر', 'الخلف', 'الخلف الأيمن', 'الجانب الأيمن', 'الأمام الأيمن'], ['من الأسفل', 'من الأسفل قليلًا', undefined, 'من الأعلى قليلًا', 'من الأعلى']),
        },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Aim = Schema.Struct(Struct.Record(['azimuth', 'polar', 'scale'], Schema.Finite));

const otherwise = (value: number) => Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(value)));

const Range = Schema.Struct({ minimum: Schema.Finite, maximum: Schema.Finite });

const range = (minimum: number, maximum: number) => Range.pipe(Schema.withConstructorDefault(Effect.succeed({ minimum, maximum })));

const View = Schema.Struct({
    azimuth: otherwise(0),
    polar: otherwise((5 * Math.PI) / 12),
    scale: otherwise(1),
    target: Schema.optionalKey(Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite])),
    fieldOfView: otherwise(Math.PI / 6),
    limits: Schema.Struct({ azimuth: range(-globalThis.Number.MAX_VALUE, globalThis.Number.MAX_VALUE), polar: range(0, Math.PI), scale: range(0.5, 8) }).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    step: Schema.Struct({ turn: otherwise(Math.PI / 12), zoom: otherwise(1.25) }).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
});

const VIEW = View.make({});

const Source = Schema.TaggedUnion({ Model: { src: Schema.String }, Scene: { scene: Schema.declare((value): value is Scene => Predicate.hasProperty(value, 'isScene')) } });

const Backend = Schema.Literals(['webgpu', 'webgl']);

const Turn = Schema.Struct({ azimuth: Schema.Finite, polar: Schema.Finite, factor: Schema.Finite });

const Message = UiSchema.TaggedEnum({ ...LoadState.cases, Lost: {}, Replaced: {}, Dragged: { aim: Aim }, Turned: Turn.fields, Returned: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const colorsOf = (styles: readonly SurfaceStyle[]) => Array.dedupe(styles.flatMap(({ uniforms }) => Object.values(uniforms).filter(Predicate.isString)));

const markSceneByReference = ({ source }: { readonly source: typeof Source.Type }) => Source.match(source, { Model: Function.identity, Scene: ({ scene }) => Equal.byReferenceUnsafe(scene) });

const clampAim = (aim: typeof Aim.Type, { limits }: typeof View.Type): typeof Aim.Type => Record.map(aim, (value, axis) => Number.clamp(value, limits[axis]));

const turnAim = ({ azimuth, polar, scale }: typeof Aim.Type, turn: typeof Turn.Type, view: typeof View.Type) => clampAim({ azimuth: azimuth + turn.azimuth, polar: polar + turn.polar, scale: scale * turn.factor }, view);

const getInitialAim = (view: typeof View.Type, near = view.azimuth): typeof Aim.Type => {
    const first = clampAim(Struct.pick(view, ['azimuth', 'polar', 'scale']), view);
    const { minimum, maximum } = view.limits.azimuth;
    const turns = (toward: number) => (toward - first.azimuth) / TURN;
    return { ...first, azimuth: first.azimuth + TURN * Number.clamp(Math.round(turns(near)), { minimum: Math.ceil(turns(minimum)), maximum: Math.floor(turns(maximum)) }) };
};

// --- [MOTION]

const createRestingPath = (value: number) => ({ target: value, sample: (_now: number) => ({ value, velocity: 0, settled: true }) });

const retargetPath = (path: ReturnType<typeof createRestingPath>, target: number, now: number, transition: Transition): typeof path => {
    const { value, velocity } = path.sample(now);
    const sampleTransition = transition.between(value, target, velocity);
    return path.target === target ? path : { target, sample: (time) => sampleTransition(time - now) };
};

const createMomentumPath = (path: ReturnType<typeof createRestingPath>, velocity: number, now: number, { turnPerPixel, limits }: { readonly turnPerPixel: number; readonly limits: { readonly minimum: number; readonly maximum: number } }): typeof path => {
    const start = path.sample(now).value;
    const target = Number.clamp(start + Momentum.make({ velocity }).distance * turnPerPixel, limits);
    const momentum = Momentum.make({ velocity, targetDistance: (target - start) / turnPerPixel });
    return {
        target,
        sample: (time) => {
            const { offset, velocity: speed, settled } = momentum.sample(time - now);
            return { value: start + offset * turnPerPixel, velocity: speed * turnPerPixel, settled };
        },
    };
};

// --- [DRAWING]

const load = <Module>(open: () => Promise<Module>) => Effect.tryPromise({ try: open, catch: WebMediaError.from({ _tag: 'Unavailable' }, 'three') });

const acquireDisposable = <Resource extends { readonly dispose: () => unknown }>(open: () => Resource) => Effect.acquireRelease(Effect.sync(open), (resource) => Effect.promise(() => Promise.resolve(resource.dispose())));

const openModel = Effect.fnUntraced(function* (src: string, renderer: WebGPURenderer) {
    const [{ LoadingManager, PMREMGenerator, Scene }, { GLTFLoader }, { DRACOLoader }, { KTX2Loader }, { MeshoptDecoder }, { RoomEnvironment }] = yield* load(() =>
        Promise.all([import('three/webgpu'), import('three/addons/loaders/GLTFLoader.js'), import('three/addons/loaders/DRACOLoader.js'), import('three/addons/loaders/KTX2Loader.js'), import('three/addons/libs/meshopt_decoder.module.js'), import('three/addons/environments/RoomEnvironment.js')]),
    );
    const manager = new LoadingManager();
    const loader = new GLTFLoader(manager)
        .setDRACOLoader(yield* acquireDisposable(() => new DRACOLoader(manager)))
        .setKTX2Loader(yield* acquireDisposable(() => new KTX2Loader(manager).detectSupport(renderer)))
        .setMeshoptDecoder(MeshoptDecoder);
    const { scene } = yield* Effect.tryPromise({ try: () => loader.loadAsync(src), catch: WebMediaError.from({ _tag: 'Unreadable' }, src) }).pipe(Effect.onInterrupt(() => Effect.sync(() => manager.abort())));
    const generator = yield* acquireDisposable(() => new PMREMGenerator(renderer));
    const room = yield* acquireDisposable(() => new RoomEnvironment());
    const { texture } = yield* acquireDisposable(() => generator.fromScene(room));
    return Object.assign(new Scene().add(scene), { environment: texture });
});

const Drawing = Mount.makeStream('SceneDrawing', { args: { source: Source, styles: Schema.Array(Schema.instanceOf(SurfaceStyle)), view: View, backend: Backend, aim: Aim, commanded: Schema.Boolean, transition: Transition } }, (canvas: HTMLCanvasElement, first, changes) =>
    Stream.callback<typeof Message.Type, WebMediaError>((queue) =>
        Effect.gen(function* () {
            yield* HtmlMount.onScreen(canvas, {}).pipe(Stream.filter(Function.identity), Stream.runHead);
            const { now } = yield* HtmlSubscription.AnimationFrames;
            const latest = MutableRef.make(first);
            const three = yield* load(() => import('three/webgpu'));
            const adapter = yield* first.backend === 'webgpu' && 'gpu' in navigator ? Effect.promise(() => navigator.gpu.requestAdapter()) : Effect.succeed(null);
            const renderer = yield* acquireDisposable(() =>
                Object.assign(new three.WebGPURenderer({ canvas, antialias: true, forceWebGL: adapter === null }), {
                    frameAutoUpdate: false,
                    onDeviceLost: () => {
                        Queue.offerUnsafe(queue, Message.Lost());
                    },
                }),
            );
            yield* Effect.tryPromise({ try: () => renderer.init(), catch: WebMediaError.from({ _tag: 'Unsupported' }, first.backend) });
            const scene = yield* Source.match(first.source, { Scene: ({ scene: sourceScene }) => Effect.succeed(sourceScene), Model: ({ src }) => openModel(src, renderer) });
            const bounds = new three.Box3().setFromObject(scene).getBoundingSphere(new three.Sphere());
            const camera = new three.PerspectiveCamera();

            const quantity = (index: number, name: string) => {
                const { styles } = MutableRef.get(latest);
                const value = styles[index]?.uniforms[name];
                const colors = getComputedStyle(canvas)
                    .getPropertyValue('--scene-colors')
                    .match(/color\([^\)]*\)/gv);
                const channels = colors?.[colorsOf(styles).indexOf(String(value))]?.match(/-?[\d.]+(?:e-?\d+)?/gv);
                return Predicate.isString(value) ? UndefinedOr.map(channels ?? undefined, (parts) => new three.Vector4().fromArray([...parts.map(globalThis.Number), 1])) : value;
            };
            const compose = Effect.fnUntraced(function* (styles: readonly SurfaceStyle[]) {
                const { mrt, output, pass } = three.TSL;
                const surface = styles.reduce<Node<'vec4'>>((color, style, index) => style.over(color, three.TSL, (name) => quantity(index, name)), output);
                const drawing = yield* acquireDisposable(() => pass(scene, camera).setMRT(mrt({ output: surface })));
                const pipeline = yield* acquireDisposable(() => new three.RenderPipeline(renderer, drawing));
                yield* Effect.tryPromise({ try: () => drawing.compileAsync(renderer), catch: WebMediaError.from({ _tag: 'Unsupported' }, first.backend) });
                return pipeline;
            });
            const pipelineRef = yield* ScopedRef.fromAcquire(compose(first.styles));

            const orbit = MutableRef.make(Record.map(first.aim, createRestingPath));
            const wakes = yield* Queue.sliding<void>(1);
            const wake = Effect.asVoid(Queue.offer(wakes, undefined));
            const reportLoaded = yield* Effect.cached(Queue.offer(queue, Message.Loaded()));
            const draw = () => {
                const { view } = MutableRef.get(latest);
                const { azimuth, polar, scale } = Record.map(MutableRef.get(orbit), ({ sample }) => sample(now()));
                const half = view.fieldOfView / 2;
                const distance = bounds.radius / Math.sin(Math.min(half, Math.atan(Math.tan(half) * camera.aspect))) / scale.value;
                const target = view.target === undefined ? bounds.center : new three.Vector3(...view.target);
                const reach = bounds.center.distanceTo(target) + bounds.radius;
                const far = distance + reach;
                Object.assign(camera, { fov: three.MathUtils.radToDeg(view.fieldOfView), far, near: Math.max(distance - reach, far * 2 ** (-DEPTH_BITS / 2)) });
                camera.position.setFromSpherical(new three.Spherical(distance, polar.value, azimuth.value).makeSafe()).add(target);
                camera.lookAt(target);
                camera.updateProjectionMatrix();
                renderer.updateFrame();
                ScopedRef.getUnsafe(pipelineRef).render();
                return ![azimuth, polar, scale].every(({ settled }) => settled);
            };
            const signal = yield* Effect.abortSignal;
            globalThis.addEventListener(
                'beforeprint',
                () => {
                    draw();
                },
                { signal },
            );

            const { serious } = yield* Pacing.Tiers;
            const play = (_scene: unknown, { width, height, ratio }: { readonly width: number; readonly height: number; readonly ratio: number }, { rate, scale, slow }: { readonly rate: number; readonly scale: number; readonly slow: Effect.Effect<void> }) => {
                const resize = Effect.sync(() => {
                    camera.aspect = width / height;
                    renderer.setPixelRatio(ratio * scale);
                    renderer.setSize(width, height, false);
                    draw();
                });
                const frames = Pacing.frames({ rate: Math.max(rate, serious.rate), slow }, Stream.fromQueue(wakes), () =>
                    Effect.tap(
                        Effect.sync(() => ({ works: draw(), behind: false })),
                        reportLoaded,
                    ),
                );
                return Stream.fromEffect(Effect.andThen(resize, frames));
            };

            const move = (updatePaths: (paths: Readonly<Record<keyof typeof Aim.Type, ReturnType<typeof createRestingPath>>>) => typeof paths) =>
                Effect.andThen(
                    Effect.sync(() => MutableRef.update(orbit, updatePaths)),
                    wake,
                );
            const hasTravel = () => MotionToken.hasTravel(canvas);
            const steer = (aim: typeof Aim.Type) => {
                const transition = hasTravel() ? MutableRef.get(latest).transition : Transition.instant;
                return move((paths) => Record.map(paths, (path, axis) => retargetPath(path, aim[axis], now(), transition)));
            };
            const turnPerPixel = () => TURN / canvas.clientHeight;
            const dragStart = MutableRef.make(Option.none<typeof Aim.Type>());
            const withDragStart = (next: (from: typeof Aim.Type) => Effect.Effect<void>) => Option.match(MutableRef.get(dragStart), { onNone: () => Effect.void, onSome: next });
            const reportAim = Effect.suspend(() => {
                MutableRef.set(dragStart, Option.none());
                return Queue.offer(queue, Message.Dragged({ aim: Record.map(MutableRef.get(orbit), Struct.get('target')) }));
            });
            const pointerPresses = Stream.mapEffect(Stream.fromEventListener(canvas, 'pointerdown'), () =>
                Effect.andThen(
                    move((paths) => Record.map(paths, ({ sample }) => createRestingPath(sample(now()).value))),
                    reportAim,
                ),
            );
            const turnGestures = Stream.mapEffect(Move.stream(canvas, { axis: { touch: 'inline' }, threshold: 4, pinch: false }), (event) =>
                Move.Event.matchOrElse(
                    event,
                    {
                        Started: () => Effect.sync(() => MutableRef.set(dragStart, Option.some(Record.map(MutableRef.get(orbit), Struct.get('target'))))),
                        Moved: ({ offset }) => withDragStart((from) => move(() => Record.map(turnAim(from, { azimuth: -offset.inline * turnPerPixel(), polar: -offset.block * turnPerPixel(), factor: 1 }, MutableRef.get(latest).view), createRestingPath))),
                        Ended: ({ velocity }) => {
                            const speeds = { azimuth: -velocity.inline, polar: -velocity.block, scale: 0 };
                            const { limits } = MutableRef.get(latest).view;
                            const fling = move((paths) => Record.map(paths, (path, axis) => createMomentumPath(path, speeds[axis], now(), { turnPerPixel: turnPerPixel(), limits: limits[axis] })));
                            return Effect.andThen(
                                withDragStart(() => (hasTravel() ? fling : Effect.void)),
                                reportAim,
                            );
                        },
                        Cancelled: ({ reason }) => Effect.andThen(reason === 'escape' ? withDragStart(steer) : Effect.void, reportAim),
                    },
                    () => Effect.void,
                ),
            );
            const zoomGestures = PanZoom.stream(canvas, { pan: false }).pipe(
                Stream.mapAccum(
                    () => 1,
                    (last, event) => {
                        const zoomBy = (factor: number) =>
                            move((paths) => {
                                MutableRef.set(dragStart, Option.none());
                                const currentAim = Record.map(paths, ({ sample }) => sample(now()).value);
                                return Record.map(turnAim(currentAim, { azimuth: 0, polar: 0, factor }, MutableRef.get(latest).view), createRestingPath);
                            });
                        return PanZoom.Event.guards.Previewed(event) ? [event.change.factor, [zoomBy(event.change.factor / last)]] : [1, PanZoom.Event.guards.Tapped(event) ? [] : [reportAim]];
                    },
                ),
                Stream.mapEffect(Function.identity),
            );
            const argumentUpdates = Stream.mapEffect(
                changes,
                Effect.fnUntraced(function* (args) {
                    const { styles } = MutableRef.get(latest);
                    const hasSameStyles = styles.length === args.styles.length && styles.every((style, index) => style.drawsLike(Array.getUnsafe(args.styles, index)));
                    yield* hasSameStyles ? Effect.void : ScopedRef.set(pipelineRef, compose(args.styles));
                    MutableRef.set(latest, args);
                    yield* args.commanded ? steer(args.aim) : wake;
                }),
            );
            const styleUpdates = Stream.mapEffect(Pacing.styleChanges(canvas), () => wake);
            yield* Stream.runDrain(SynchronousStream.merge<unknown, WebMediaError, never>([pointerPresses, turnGestures, zoomGestures, argumentUpdates, styleUpdates, Pacing.playWhileVisible(canvas, Stream.succeed({ margin: '0px' }), play)]));
        }),
    ).pipe(Stream.catch((error) => Stream.fromEffect(error.pipe(Cause.fail, Effect.logWarning, Effect.as(Message.FailedLoad()))))),
);

const SceneViewport = Object.assign(
    Html.component({
        name: 'SceneViewport',
        props: Schema.Struct({ source: Source, alt: Schema.NonEmptyString, poster: Schema.optionalKey(Picture.Still), styles: Schema.optionalKey(Schema.Array(Schema.instanceOf(SurfaceStyle))), view: Schema.optionalKey(View), backend: Schema.optionalKey(Backend), transition: Schema.optionalKey(Transition) }),
        model: Schema.Struct({ ...LoadState.fields, aim: Aim, commanded: Schema.Boolean }),
        message: Message,
        reads: { locale: { provider: LocaleProvider, optional: true } },
    }).make({
        init: ({ props }) => {
            markSceneByReference(props);
            return { ...LoadState.initial, aim: getInitialAim(props.view ?? VIEW), commanded: false };
        },
        onPropsChange: (props, previous) => {
            markSceneByReference(props);
            const moved = Equal.equals(props.view, previous.view) ? undefined : Message.Returned();
            return Equal.equals(props.source, previous.source) && props.backend === previous.backend ? moved : Message.Replaced();
        },
        subscriptions: ({ model, props }) => [Source.guards.Model(props.source) && LoadState.reconnected(model)],
        update: ($, message) => {
            const { view = VIEW } = $.props;
            const { aim, status } = $.model;
            return Message.matchOrElse(
                message,
                {
                    Dragged: (event) => $.evolve({ aim: clampAim(event.aim, view), commanded: false }),
                    Turned: (turn) => $.evolve({ aim: turnAim(aim, turn, view), commanded: true }),
                    Returned: () => $.evolve({ aim: getInitialAim(view, aim.azimuth), commanded: true }),
                    Replaced: () => $.evolve({ ...LoadState.next($.model, Message.Reloaded()), aim: getInitialAim(view), commanded: false }),
                    Lost: () => $.evolve(LoadState.next($.model, status === 'loaded' ? Message.Reloaded() : Message.FailedLoad())),
                },
                (loading) => $.evolve(LoadState.next($.model, loading)),
            );
        },
        view: (h, { attempt, status, aim, commanded }) => {
            const { source, alt, poster, styles = [], view = VIEW, backend = 'webgpu', transition = MotionScheme.default.transitions['spatial-slow'] } = h.props;
            const { turn, zoom } = view.step;
            const text = localization(h.reads.locale);
            const createTurn = (change: Partial<typeof Turn.Type>) => Message.Turned({ azimuth: 0, polar: 0, factor: 1, ...change });
            const zoomIn = createTurn({ factor: zoom });
            const zoomOut = createTurn({ factor: 1 / zoom });
            const arrows = (share: number) => [
                { key: 'ArrowLeft', message: createTurn({ azimuth: turn * share }) },
                { key: 'ArrowRight', message: createTurn({ azimuth: -turn * share }) },
                { key: 'ArrowUp', message: createTurn({ polar: turn * share }) },
                { key: 'ArrowDown', message: createTurn({ polar: -turn * share }) },
            ];
            const keys = [...arrows(3).map((row) => ({ ...row, shift: true })), ...arrows(1), { key: '+', message: zoomIn }, { key: '=', message: zoomIn }, { key: '-', message: zoomOut }, { key: 'Home', message: Message.Returned() }];
            const eighths = (angle: number) => Math.round((8 * angle) / TURN);
            const isLoaded = status === 'loaded';
            const button = (label: string, icon: typeof Plus, message: typeof Message.Type) => h.button.attrs({ type: 'button', 'aria-label': label }).on('click', message).children(Icon(h, icon));
            return status === 'error'
                ? LoadState.failure(h, { kind: 'model', name: alt, href: Source.match(source, { Model: ({ src }) => src, Scene: () => undefined }), extent: poster?.image, locale: h.reads.locale })
                : h.div.attrs({ class: 'part-root part-SceneViewport-root', 'data-status': status, dir: 'ltr' }).children(
                      h.output.attrs({ 'data-visually-hidden': '' }).children(commanded ? text.viewDescription({ side: ((eighths(aim.azimuth) % 8) + 8) % 8, height: eighths(Math.PI / 2 - aim.polar) + 2, scale: aim.scale }) : ''),
                      poster === undefined ? undefined : h.div.attrs({ class: 'part-poster part-SceneViewport-poster', 'aria-hidden': 'true' }).children(Picture(h, { key: 'poster', props: { ...poster, sizes: '100vw', priority: 'deferred' } })),
                      h.canvas
                          .key(`${attempt}`)
                          .attrs({ role: 'img', 'aria-label': alt, tabindex: isLoaded ? '0' : undefined })
                          .style({
                              '--scene-colors':
                                  colorsOf(styles)
                                      .map((color) => `color-mix(in srgb-linear, ${color}, transparent 0%)`)
                                      .join(' ') || undefined,
                          })
                          .on('keydown', HtmlKeyboard.shortcuts(keys.map((row) => ({ ...row, repeat: true }))), { preventDefault: true })
                          .onMount(Drawing({ source, styles, view, backend, aim, commanded, transition })),
                      h.div
                          .attrs({ role: 'group', class: 'part-toolbar part-SceneViewport-toolbar', 'aria-label': text.view, hidden: isLoaded ? undefined : '' })
                          .children(button(text.left, RotateCcw, createTurn({ azimuth: turn })), button(text.right, RotateCw, createTurn({ azimuth: -turn })), button(text.zoomOut, Minus, zoomOut), button(text.first, Maximize, Message.Returned()), button(text.zoomIn, Plus, zoomIn)),
                  );
        },
    }),
    { Source, View, Backend },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SceneViewport };
