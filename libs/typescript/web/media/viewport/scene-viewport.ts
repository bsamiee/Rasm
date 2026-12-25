import type { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { Pacing } from '@rasm/web-effects/pacing';
import { Move } from '@rasm/web-interaction/pointer/move';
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

const seen =
    (sides: readonly string[], heights: readonly (string | undefined)[]) =>
    ({ side, height, scale }: { readonly side: number; readonly height: number; readonly scale: number }, format: Format) =>
        format.list([sides[side], heights[height], format.number(scale, { style: 'percent' })].filter(Predicate.isString), { type: 'unit' });

const messages = translate(
    'en',
    {
        view: 'View',
        left: 'Turn left',
        right: 'Turn right',
        nearer: 'Zoom in',
        farther: 'Zoom out',
        first: 'First view',
        seen: seen(['front', 'front left', 'left side', 'back left', 'back', 'back right', 'right side', 'front right'], ['from below', 'from slightly below', undefined, 'from slightly above', 'from above']),
    },
    {
        fa: { view: 'نما', left: 'چرخش به چپ', right: 'چرخش به راست', nearer: 'بزرگ‌نمایی', farther: 'کوچک‌نمایی', first: 'نمای نخست', seen: seen(['جلو', 'جلو چپ', 'سمت چپ', 'پشت چپ', 'پشت', 'پشت راست', 'سمت راست', 'جلو راست'], ['از زیر', 'کمی از پایین', undefined, 'کمی از بالا', 'از بالا']) },
        ar: {
            view: 'العرض',
            left: 'تدوير إلى اليسار',
            right: 'تدوير إلى اليمين',
            nearer: 'تكبير',
            farther: 'تصغير',
            first: 'العرض الأول',
            seen: seen(['الأمام', 'الأمام الأيسر', 'الجانب الأيسر', 'الخلف الأيسر', 'الخلف', 'الخلف الأيمن', 'الجانب الأيمن', 'الأمام الأيمن'], ['من الأسفل', 'من الأسفل قليلًا', undefined, 'من الأعلى قليلًا', 'من الأعلى']),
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

const marked = ({ source }: { readonly source: typeof Source.Type }) => Source.match(source, { Model: Function.identity, Scene: ({ scene }) => Equal.byReferenceUnsafe(scene) });

const within = (aim: typeof Aim.Type, { limits }: typeof View.Type): typeof Aim.Type => Record.map(aim, (value, axis) => Number.clamp(value, limits[axis]));

const turned = ({ azimuth, polar, scale }: typeof Aim.Type, by: typeof Turn.Type, view: typeof View.Type) => within({ azimuth: azimuth + by.azimuth, polar: polar + by.polar, scale: scale * by.factor }, view);

const firstAim = (view: typeof View.Type, near = view.azimuth): typeof Aim.Type => {
    const first = within(Struct.pick(view, ['azimuth', 'polar', 'scale']), view);
    const { minimum, maximum } = view.limits.azimuth;
    const turns = (toward: number) => (toward - first.azimuth) / TURN;
    return { ...first, azimuth: first.azimuth + TURN * Number.clamp(Math.round(turns(near)), { minimum: Math.ceil(turns(minimum)), maximum: Math.floor(turns(maximum)) }) };
};

// --- [MOTION]

const rested = (value: number) => ({ to: value, at: (_now: number) => ({ value, velocity: 0, settled: true }) });

const toward = (path: ReturnType<typeof rested>, to: number, now: number, transition: Transition): typeof path => {
    const { value, velocity } = path.at(now);
    const at = transition.between(value, to, velocity);
    return path.to === to ? path : { to, at: (time) => at(time - now) };
};

const thrown = (path: ReturnType<typeof rested>, velocity: number, now: number, { turnPerPixel, limits }: { readonly turnPerPixel: number; readonly limits: { readonly minimum: number; readonly maximum: number } }): typeof path => {
    const from = path.at(now).value;
    const to = Number.clamp(from + Momentum.make({ velocity }).distance * turnPerPixel, limits);
    const momentum = Momentum.make({ velocity, targetDistance: (to - from) / turnPerPixel });
    return {
        to,
        at: (time) => {
            const { offset, velocity: speed, settled } = momentum.sample(time - now);
            return { value: from + offset * turnPerPixel, velocity: speed * turnPerPixel, settled };
        },
    };
};

// --- [DRAWING]

const load = <Module>(open: () => Promise<Module>) => Effect.tryPromise({ try: open, catch: WebMediaError.from({ _tag: 'Unavailable' }, 'three') });

const disposed = <Resource extends { readonly dispose: () => unknown }>(open: () => Resource) => Effect.acquireRelease(Effect.sync(open), (resource) => Effect.promise(() => Promise.resolve(resource.dispose())));

const openModel = Effect.fnUntraced(function* (src: string, renderer: WebGPURenderer) {
    const [{ LoadingManager, PMREMGenerator, Scene }, { GLTFLoader }, { DRACOLoader }, { KTX2Loader }, { MeshoptDecoder }, { RoomEnvironment }] = yield* load(() =>
        Promise.all([import('three/webgpu'), import('three/addons/loaders/GLTFLoader.js'), import('three/addons/loaders/DRACOLoader.js'), import('three/addons/loaders/KTX2Loader.js'), import('three/addons/libs/meshopt_decoder.module.js'), import('three/addons/environments/RoomEnvironment.js')]),
    );
    const manager = new LoadingManager();
    const loader = new GLTFLoader(manager)
        .setDRACOLoader(yield* disposed(() => new DRACOLoader(manager)))
        .setKTX2Loader(yield* disposed(() => new KTX2Loader(manager).detectSupport(renderer)))
        .setMeshoptDecoder(MeshoptDecoder);
    const { scene } = yield* Effect.tryPromise({ try: () => loader.loadAsync(src), catch: WebMediaError.from({ _tag: 'Unreadable' }, src) }).pipe(Effect.onInterrupt(() => Effect.sync(() => manager.abort())));
    const generator = yield* disposed(() => new PMREMGenerator(renderer));
    const room = yield* disposed(() => new RoomEnvironment());
    const { texture } = yield* disposed(() => generator.fromScene(room));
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
            const renderer = yield* disposed(() =>
                Object.assign(new three.WebGPURenderer({ canvas, antialias: true, forceWebGL: adapter === null }), {
                    frameAutoUpdate: false,
                    onDeviceLost: () => {
                        Queue.offerUnsafe(queue, Message.Lost());
                    },
                }),
            );
            yield* Effect.tryPromise({ try: () => renderer.init(), catch: WebMediaError.from({ _tag: 'Unsupported' }, first.backend) });
            const scene = yield* Source.match(first.source, { Scene: ({ scene: given }) => Effect.succeed(given), Model: ({ src }) => openModel(src, renderer) });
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
                const surface = styles.reduce<Node<'vec4'>>((shown, style, index) => style.over(shown, three.TSL, (name) => quantity(index, name)), output);
                const drawing = yield* disposed(() => pass(scene, camera).setMRT(mrt({ output: surface })));
                const pipeline = yield* disposed(() => new three.RenderPipeline(renderer, drawing));
                yield* Effect.tryPromise({ try: () => drawing.compileAsync(renderer), catch: WebMediaError.from({ _tag: 'Unsupported' }, first.backend) });
                return pipeline;
            });
            const composed = yield* ScopedRef.fromAcquire(compose(first.styles));

            const orbit = MutableRef.make(Record.map(first.aim, rested));
            const wakes = yield* Queue.sliding<void>(1);
            const wake = Effect.asVoid(Queue.offer(wakes, undefined));
            const loaded = yield* Effect.cached(Queue.offer(queue, Message.Loaded()));
            const draw = () => {
                const { view } = MutableRef.get(latest);
                const { azimuth, polar, scale } = Record.map(MutableRef.get(orbit), ({ at }) => at(now()));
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
                ScopedRef.getUnsafe(composed).render();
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
                const resized = Effect.sync(() => {
                    camera.aspect = width / height;
                    renderer.setPixelRatio(ratio * scale);
                    renderer.setSize(width, height, false);
                    draw();
                });
                const frames = Pacing.frames({ rate: Math.max(rate, serious.rate), slow }, Stream.fromQueue(wakes), () =>
                    Effect.tap(
                        Effect.sync(() => ({ works: draw(), behind: false })),
                        loaded,
                    ),
                );
                return Stream.fromEffect(Effect.andThen(resized, frames));
            };

            const move = (next: (held: Readonly<Record<keyof typeof Aim.Type, ReturnType<typeof rested>>>) => typeof held) =>
                Effect.andThen(
                    Effect.sync(() => MutableRef.update(orbit, next)),
                    wake,
                );
            const travels = () => MotionToken.hasTravel(canvas);
            const steer = (aim: typeof Aim.Type) => {
                const transition = travels() ? MutableRef.get(latest).transition : Transition.instant;
                return move((held) => Record.map(held, (path, axis) => toward(path, aim[axis], now(), transition)));
            };
            const turnPerPixel = () => TURN / canvas.clientHeight;
            const grabbed = MutableRef.make(Option.none<typeof Aim.Type>());
            const dragged = (next: (from: typeof Aim.Type) => Effect.Effect<void>) => Option.match(MutableRef.get(grabbed), { onNone: () => Effect.void, onSome: next });
            const reported = Effect.suspend(() => {
                MutableRef.set(grabbed, Option.none());
                return Queue.offer(queue, Message.Dragged({ aim: Record.map(MutableRef.get(orbit), Struct.get('to')) }));
            });
            const pressed = Stream.mapEffect(Stream.fromEventListener(canvas, 'pointerdown'), () =>
                Effect.andThen(
                    move((held) => Record.map(held, ({ at }) => rested(at(now()).value))),
                    reported,
                ),
            );
            const turns = Stream.mapEffect(Move.stream(canvas, { axis: { touch: 'inline' }, threshold: 4, pinch: false }), (event) =>
                Move.Event.matchOrElse(
                    event,
                    {
                        Started: () => Effect.sync(() => MutableRef.set(grabbed, Option.some(Record.map(MutableRef.get(orbit), Struct.get('to'))))),
                        Moved: ({ offset }) => dragged((from) => move(() => Record.map(turned(from, { azimuth: -offset.inline * turnPerPixel(), polar: -offset.block * turnPerPixel(), factor: 1 }, MutableRef.get(latest).view), rested))),
                        Ended: ({ velocity }) => {
                            const speeds = { azimuth: -velocity.inline, polar: -velocity.block, scale: 0 };
                            const { limits } = MutableRef.get(latest).view;
                            const fling = move((held) => Record.map(held, (path, axis) => thrown(path, speeds[axis], now(), { turnPerPixel: turnPerPixel(), limits: limits[axis] })));
                            return Effect.andThen(
                                dragged(() => (travels() ? fling : Effect.void)),
                                reported,
                            );
                        },
                        Cancelled: ({ reason }) => Effect.andThen(reason === 'escape' ? dragged(steer) : Effect.void, reported),
                    },
                    () => Effect.void,
                ),
            );
            const zooms = PanZoom.stream(canvas, { pan: false }).pipe(
                Stream.mapAccum(
                    () => 1,
                    (last, event) => {
                        const zoomed = (factor: number) =>
                            move((held) => {
                                MutableRef.set(grabbed, Option.none());
                                const shown = Record.map(held, ({ at }) => at(now()).value);
                                return Record.map(turned(shown, { azimuth: 0, polar: 0, factor }, MutableRef.get(latest).view), rested);
                            });
                        return PanZoom.Event.guards.Previewed(event) ? [event.change.factor, [zoomed(event.change.factor / last)]] : [1, PanZoom.Event.guards.Tapped(event) ? [] : [reported]];
                    },
                ),
                Stream.mapEffect(Function.identity),
            );
            const updated = Stream.mapEffect(
                changes,
                Effect.fnUntraced(function* (args) {
                    const { styles } = MutableRef.get(latest);
                    const alike = styles.length === args.styles.length && styles.every((style, index) => style.drawsLike(Array.getUnsafe(args.styles, index)));
                    yield* alike ? Effect.void : ScopedRef.set(composed, compose(args.styles));
                    MutableRef.set(latest, args);
                    yield* args.commanded ? steer(args.aim) : wake;
                }),
            );
            const restyled = Stream.mapEffect(Pacing.styleChanges(canvas), () => wake);
            yield* Stream.runDrain(Stream.mergeAll<unknown, WebMediaError, never>([pressed, turns, zooms, updated, restyled, Pacing.playWhileVisible(canvas, Stream.succeed({ margin: '0px' }), play)], { concurrency: 'unbounded' }));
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
            marked(props);
            return { ...LoadState.initial, aim: firstAim(props.view ?? VIEW), commanded: false };
        },
        onPropsChange: (props, previous) => {
            marked(props);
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
                    Dragged: (to) => $.evolve({ aim: within(to.aim, view), commanded: false }),
                    Turned: (by) => $.evolve({ aim: turned(aim, by, view), commanded: true }),
                    Returned: () => $.evolve({ aim: firstAim(view, aim.azimuth), commanded: true }),
                    Replaced: () => $.evolve({ ...LoadState.next($.model, Message.Reloaded()), aim: firstAim(view), commanded: false }),
                    Lost: () => $.evolve(LoadState.next($.model, status === 'loaded' ? Message.Reloaded() : Message.FailedLoad())),
                },
                (loading) => $.evolve(LoadState.next($.model, loading)),
            );
        },
        view: (h, { attempt, status, aim, commanded }) => {
            const { source, alt, poster, styles = [], view = VIEW, backend = 'webgpu', transition = MotionScheme.default.transitions['spatial-slow'] } = h.props;
            const { turn, zoom } = view.step;
            const text = messages(h.reads.locale);
            const by = (change: Partial<typeof Turn.Type>) => Message.Turned({ azimuth: 0, polar: 0, factor: 1, ...change });
            const nearer = by({ factor: zoom });
            const farther = by({ factor: 1 / zoom });
            const arrows = (share: number) => [
                { key: 'ArrowLeft', message: by({ azimuth: turn * share }) },
                { key: 'ArrowRight', message: by({ azimuth: -turn * share }) },
                { key: 'ArrowUp', message: by({ polar: turn * share }) },
                { key: 'ArrowDown', message: by({ polar: -turn * share }) },
            ];
            const keys = [...arrows(3).map((row) => ({ ...row, shift: true })), ...arrows(1), { key: '+', message: nearer }, { key: '=', message: nearer }, { key: '-', message: farther }, { key: 'Home', message: Message.Returned() }];
            const eighths = (angle: number) => Math.round((8 * angle) / TURN);
            const isLoaded = status === 'loaded';
            const button = (label: string, icon: typeof Plus, message: typeof Message.Type) => h.button.attrs({ type: 'button', 'aria-label': label }).on('click', message).children(Icon(h, icon));
            return status === 'error'
                ? LoadState.failure(h, { kind: 'model', name: alt, href: Source.match(source, { Model: ({ src }) => src, Scene: () => undefined }), extent: poster?.image, locale: h.reads.locale })
                : h.div.attrs({ part: 'root SceneViewport-root', 'data-status': status, dir: 'ltr' }).children(
                      h.output.attrs({ 'data-visually-hidden': '' }).children(commanded ? text.seen({ side: ((eighths(aim.azimuth) % 8) + 8) % 8, height: eighths(Math.PI / 2 - aim.polar) + 2, scale: aim.scale }) : ''),
                      poster === undefined ? undefined : h.div.attrs({ part: 'poster SceneViewport-poster', 'aria-hidden': 'true' }).children(Picture(h, { key: 'poster', props: { ...poster, sizes: '100vw', priority: 'deferred' } })),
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
                          .attrs({ role: 'group', part: 'toolbar SceneViewport-toolbar', 'aria-label': text.view, hidden: isLoaded ? undefined : '' })
                          .children(button(text.left, RotateCcw, by({ azimuth: turn })), button(text.right, RotateCw, by({ azimuth: -turn })), button(text.farther, Minus, farther), button(text.first, Maximize, Message.Returned()), button(text.nearer, Plus, nearer)),
                  );
        },
    }),
    { Source, View, Backend },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SceneViewport };
