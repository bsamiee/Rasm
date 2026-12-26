import { Array, Cause, Effect, Function, Match, Number, Option, Predicate, RcRef, Record, Ref, Schema, Stream, Struct } from 'effect';
import { Component, Mount, type View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Decoration } from '#/decoration';
import { Domain } from '#/generated/domain';
import { Influence } from '#/generated/influence';
import { ToneMap } from '#/generated/tone-map';
import { Pacing } from '#/pacing';
import { Paint } from '#/paint';
import { Quantity } from '#/quantity';
import { RenderingContext } from '#/rendering-context';

// --- [VALUES] --------------------------------------------------------------------------

const STEPS = 255;

// --- [TYPES] ---------------------------------------------------------------------------

const Pair = Schema.Tuple([Quantity, Quantity]);

interface AsSetting extends Struct.Lambda {
    <A>(self: A): Schema.optionalKey<A extends number ? typeof Quantity : typeof Pair>;
    readonly '~lambda.out': Schema.optionalKey<this['~lambda.in'] extends number ? typeof Quantity : typeof Pair>;
}

const settings = Struct.lambda<AsSetting>((value) => Schema.optionalKey(Predicate.isNumber(value) ? Quantity : Pair));

const Settings = Schema.Record(Schema.String, Schema.Union([Quantity, Pair]));

const Values = Schema.Record(Schema.String, Schema.Union([Schema.Finite, Schema.Tuple([Schema.Finite, Schema.Finite])]));

const Pass = Schema.Struct({ fragment: Schema.String, scale: Schema.Finite, resolution: Schema.Finite, steps: Schema.Union([Schema.Finite, Schema.Literal('halving')]), rate: Schema.Finite, initial: Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]), hasMipmaps: Schema.Boolean });

const Program = Schema.Struct({ params: Values, domain: Values, record: Values, moves: Schema.NullOr(Schema.Array(Schema.String)), settles: Schema.Finite, quality: Schema.Finite, colored: Schema.Boolean, passes: Schema.Array(Pass) });

type ParamSettings<Values> = { readonly [Key in keyof Values]?: Values[Key] extends number ? typeof Quantity.Type : Values[Key] extends readonly number[] ? typeof Pair.Type : (typeof Settings.Type)[string] };

type ShaderOptions<Owner, ShaderProgram extends typeof Program.Type> = Omit<Owner, 'program' | 'params' | 'records'> & { readonly program: ShaderProgram; readonly params?: ParamSettings<ShaderProgram['params']>; readonly records?: readonly ParamSettings<ShaderProgram['record']>[] };

type Picture = HTMLImageElement | HTMLVideoElement | HTMLCanvasElement;

const Layer = Schema.Struct({
    program: Program,
    params: Settings.pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    records: Settings.pipe(Schema.Array, Schema.withConstructorDefault(Effect.succeed([]))),
    domain: Schema.Struct(Struct.map(Domain.params, settings)).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    toneMap: Schema.Struct({ ...Struct.map(ToneMap.params, settings), screen: Schema.optionalKey(Schema.Literals(ToneMap.screens)), order: Schema.optionalKey(Schema.Literals([1, 2, 3, 4])) }).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    ramp: Paint.Stop.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray, Schema.optionalKey),
    quality: Schema.optionalKey(Schema.Finite),
});

const fields = {
    ...Decoration.fields,
    ...Layer.fields,
    over: Layer.pipe(Schema.Array, Schema.withConstructorDefault(Effect.succeed([]))),
    influence: Schema.optionalKey(Schema.Struct(Struct.map(Influence.params, settings))),
    fallback: Paint.pipe(Schema.Array, Schema.withConstructorDefault(Effect.succeed([]))),
    speed: Quantity.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    start: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(8))),
    rate: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(60))),
    maxPixelRatio: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(2))),
    margin: Schema.String.pipe(Schema.withConstructorDefault(Effect.succeed('100px'))),
};

const Scene = Schema.Struct({
    form: Schema.Struct({ ...Struct.pick(fields, ['rate', 'maxPixelRatio', 'margin', 'bleed']), influence: Schema.Finite, layers: Schema.Struct({ ...Struct.pick(Program.fields, ['passes']), cell: Schema.Finite, aspect: Schema.Finite }).pipe(Schema.Array) }),
    look: Schema.Struct({
        ...Struct.pick(fields, ['speed', 'start']),
        influence: Settings,
        layers: Schema.Struct({ params: Settings, domain: Settings, toneMap: Settings, records: Schema.Array(Settings), places: Quantity.pipe(Schema.Array, Schema.Array), ...Struct.pick(Program.fields, ['moves', 'settles', 'colored']) }).pipe(Schema.Array),
    }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const mixStops = (stops: readonly { readonly position: number; readonly color: string }[], position: number): string => {
    const index = stops.findLastIndex((stop) => stop.position <= position);
    const { [Math.max(index, 0)]: from = { position: 0, color: 'transparent' }, [index + 1]: to = from } = stops;
    return `color-mix(in oklab, ${to.color} ${100 * Number.clamp((position - from.position) / (to.position - from.position) || 0, { minimum: 0, maximum: 1 })}%, ${from.color})`;
};

const drawRamp = (painter: OffscreenCanvasRenderingContext2D, colors: readonly string[], places: readonly (readonly number[])[]): OffscreenCanvas => {
    const [, rows] = Array.mapAccum(places, 0, (from, row) => [from + row.length, row.map((position, index) => ({ position, color: colors[from + index] ?? 'transparent' }))]);
    Object.assign(painter.canvas, { height: places.length });
    rows.forEach((stops, row) => {
        Array.makeBy(STEPS + 1, (shade) => Object.assign(painter, { fillStyle: mixStops(stops, shade / STEPS) }).fillRect(shade, row, 1, 1));
    });
    return painter.canvas;
};

const omitUndefined = (values: Record.ReadonlyRecord<string, (typeof Settings.Type)[string] | undefined>): typeof Settings.Type => Record.filter(values, Predicate.isNotUndefined);

const measurePicture = (picture: Picture): readonly [width: number, height: number] =>
    Match.value(picture).pipe(
        Match.when(Match.instanceOf(HTMLVideoElement), ({ readyState, HAVE_CURRENT_DATA, videoWidth, videoHeight }) => (readyState < HAVE_CURRENT_DATA ? ([0, 0] as const) : ([videoWidth, videoHeight] as const))),
        Match.when(Match.instanceOf(HTMLImageElement), ({ naturalWidth, naturalHeight }) => [naturalWidth, naturalHeight] as const),
        Match.orElse(({ width, height }) => [width, height] as const),
    );

const placePicture = (picture: Picture, box: { readonly width: number; readonly height: number }): readonly [x: number, y: number, width: number, height: number] => {
    const { objectFit, objectPosition } = getComputedStyle(picture);
    const [width, height] = measurePicture(picture);
    const widthRatio = box.width / width;
    const heightRatio = box.height / height;
    const contain = Math.min(widthRatio, heightRatio);
    const cover = Math.max(widthRatio, heightRatio);
    const [wide, high] = Record.get<string, readonly [number, number]>({ contain: [contain, contain], cover: [cover, cover], none: [1, 1], 'scale-down': [Math.min(contain, 1), Math.min(contain, 1)] }, objectFit).pipe(Option.getOrElse(() => [widthRatio, heightRatio] as const));
    const renderedSize = [width * wide, height * high] as const;
    const [left = 0, top = 0] = Array.zipWith(objectPosition.match(/calc\([^\)]*\)|\S+/gv) ?? [], [box.width - renderedSize[0], box.height - renderedSize[1]], (place, free) =>
        Number.sumAll(
            place
                .replace('calc(', '')
                .replaceAll(/(?<sign>[+\-]) /gv, '$<sign>')
                .split(' ')
                .map((term) => globalThis.Number.parseFloat(term) * (term.includes('%') ? free / 100 : 1)),
        ),
    );
    return [left / box.width, 1 - (top + renderedSize[1]) / box.height, renderedSize[0] / box.width, renderedSize[1] / box.height];
};

const isSingle = (value: (typeof Settings.Type)[string]): value is typeof Quantity.Type => Predicate.isNumber(value) || Predicate.hasProperty(value, 'follows');

const read = (values: typeof Settings.Type, style: CSSStyleDeclaration) => Record.map(values, (value) => (isSingle(value) ? Quantity.read(value, style) : value.map((part) => Quantity.read(part, style))));

const least = (value: typeof Quantity.Type): number => (Predicate.isNumber(value) ? value : Math.min(value.from, value.to));

const listSignals = (value: unknown): readonly string[] => (Predicate.isObjectOrArray(value) ? Object.entries<unknown>(value).flatMap(([key, entry]) => (key === 'follows' && Predicate.isString(entry) ? [entry.startsWith('--') ? entry : `--${entry}`] : listSignals(entry))) : []);

const readPresses = (signals: CSSStyleDeclaration, now: number, life: number) =>
    Array.chunksOf(signals.getPropertyValue('--presses').split(' ').map(globalThis.Number), 5).flatMap(([x, y = 0, began = 0, ended = 0, strength = 0]) => {
        const age = now - began;
        return strength > 0 && age <= life ? [[(x + 1) / 2, (y + 1) / 2, age, ended < 0 ? -1 : now - ended, strength, 0, 0, 0]] : [];
    });

const resolveLayer = (
    { params: paramSettings, domain: domainSettings, toneMap: toneSettings, records, places: rampPositions, moves, settles, colored }: (typeof Scene.Type)['look']['layers'][number],
    colors: readonly string[],
    painter: OffscreenCanvasRenderingContext2D,
    signals: CSSStyleDeclaration,
    { start, seconds }: { readonly start: number; readonly seconds: number },
) => {
    const params = read(paramSettings, signals);
    const domain = read(domainSettings, signals);
    const toneMap = read(toneSettings, signals);
    const places = rampPositions.map((row) => row.map((place) => Quantity.read(place, signals)));
    const { warp = 0, warpSpeed = 0, grainRate = 0 } = Record.filter({ ...domain, ...toneMap }, Predicate.isNumber);
    const flows = moves === null || warp * warpSpeed !== 0 || moves.flatMap((name) => params[name] ?? 0).some((value) => value !== 0);
    return {
        params,
        settles,
        goes: flows || grainRate > 0,
        values: {
            ...Record.mapKeys(domain, (name) => `domainValues.${name}`),
            ...Record.mapKeys(toneMap, (name) => `toneValues.${name}`),
            'layerValues.colored': globalThis.Number(colored),
            'layerValues.beat': Math.floor(seconds * grainRate),
            'frameValues.time': flows ? start + seconds : start,
            'frameValues.count': records.length,
        },
        ramp: { content: { colors, places }, paint: () => drawRamp(painter, colors, places) },
        records: records.map((record) => Object.values(read(record, signals)).flatMap((value) => (Predicate.isNumber(value) ? [value, 0] : value))),
    };
};

const watch = Effect.fnUntraced(function* (canvas: HTMLCanvasElement, slots: readonly number[], upload: (picture: Picture, slot: number) => Effect.Effect<boolean>) {
    const host = canvas.closest('[data-effect]')?.parentElement ?? canvas;
    const holder = canvas.nextElementSibling;
    const pictureState = yield* Ref.make<{ readonly pictures: readonly Picture[]; readonly complete: boolean }>({ pictures: [], complete: slots.length === 0 });
    const setPlaying = Effect.fnUntraced(function* (runs: boolean) {
        const { pictures } = yield* Ref.get(pictureState);
        yield* Effect.forEach(
            pictures.filter((picture) => picture instanceof HTMLVideoElement).filter((video) => video.autoplay && holder?.contains(video) === true && (video.paused || video.currentTime === 0) === runs),
            (video) => (runs ? Effect.ignore(Effect.tryPromise({ try: () => video.play(), catch: (error) => new Cause.UnknownError(error) })) : Effect.sync(() => video.pause())),
            { discard: true },
        );
    });
    yield* Effect.addFinalizer(() => setPlaying(false));
    const uploadPictures = Effect.gen(function* () {
        const pictures = Array.fromIterable(holder?.querySelectorAll<Picture>('img, video, canvas') ?? host.querySelectorAll<Picture>(':scope > :is(img, video), :scope > picture > img'));
        const requestedPictures = slots.map((slot) => ({ slot, picture: pictures[slot] }));
        const ready = yield* Effect.forEach(requestedPictures, ({ slot, picture }) => (picture !== undefined && measurePicture(picture)[0] > 0 ? upload(picture, slot) : Effect.succeed(false)));
        yield* Ref.set(pictureState, { pictures, complete: ready.every(Function.identity) });
        const videoUploads = requestedPictures.flatMap(({ slot, picture }) => (picture instanceof HTMLVideoElement ? [Stream.mapEffect(Pacing.videoFrames(picture), () => upload(picture, slot))] : []));
        return Stream.prepend(Stream.mergeAll(videoUploads, { concurrency: 'unbounded' }), [true]);
    });
    const loads = ['load', 'loadeddata'].map((type) => Stream.fromEventListener(host, type, { capture: true }));
    const changes = Stream.mergeAll(loads, { concurrency: 'unbounded' }).pipe(
        Stream.map(Function.constVoid),
        Stream.prepend([undefined]),
        Stream.switchMap(() => Stream.unwrap(uploadPictures)),
    );
    return { pictureState, setPlaying, changes };
});

const Draw = Mount.make('Shader', { args: Scene }, (canvas: HTMLCanvasElement, { look: first }, changes) =>
    Effect.gen(function* () {
        const shared = yield* RenderingContext;
        const elapsed = yield* Ref.make(0);
        const look = yield* Ref.make(first);
        const looks = Stream.map(changes, (scene) => scene.look).pipe(Stream.tap((next) => Ref.set(look, next)));
        const style = getComputedStyle(canvas);
        const signals = getComputedStyle(canvas.parentElement ?? canvas);
        const renderLoop = Effect.gen(function* () {
            const rendering = yield* RcRef.get(shared);
            const play = Effect.fnUntraced(function* (
                { influence, layers, bleed, maxPixelRatio, rate }: (typeof Scene.Type)['form'],
                { ratio: pixels, ...box }: { readonly width: number; readonly height: number; readonly ratio: number },
                tier: { readonly rate: number; readonly scale: number; readonly slow: Effect.Effect<void> },
            ) {
                const ratio = Math.min(pixels, maxPixelRatio) * tier.scale;
                const surface = yield* rendering.surface({
                    influence: influence > 0 ? Influence.passes.map((pass) => ({ ...pass, resolution: influence })) : [],
                    layers: layers.map(({ passes, cell, aspect }) => passes.map((pass, index) => (cell > 1 && index === passes.length - 1 && pass.resolution === 0 ? { ...pass, cells: [Math.max(1, Math.round(cell * ratio)), Math.max(1, Math.round(cell * aspect * ratio))] as const } : pass))),
                    width: Math.max(1, Math.round(box.width * ratio)),
                    height: Math.max(1, Math.round(box.height * ratio)),
                });
                const painter = yield* Effect.fromNullishOr(canvas.getContext('2d', { colorSpace: rendering.colorSpace }));
                const shades = yield* Effect.fromNullishOr(new OffscreenCanvas(STEPS + 1, 1).getContext('2d', { colorSpace: rendering.colorSpace }));
                const media = yield* watch(canvas, surface.pictureSlots, surface.picture);
                const paint = Effect.fnUntraced(function* (time: number, gap: number) {
                    const { pictures } = yield* Ref.get(media.pictureState);
                    const { start, speed, influence: influenceSettings, layers: drawings } = yield* Ref.get(look);
                    const paused = signals.getPropertyValue('--motion-ambient').trim() === 'paused';
                    const flow = Quantity.read(speed, signals);
                    const delta = paused ? 0 : gap;
                    const seconds = yield* Ref.updateAndGet(elapsed, (before) => before + delta * flow);
                    const touch = read(influenceSettings, signals);
                    const { life = 0, duration = 0, bounce = 0, ringLife = 0 } = Record.filter(touch, Predicate.isNumber);
                    const presses = readPresses(signals, time / 1000, ringLife);
                    const colors = style.getPropertyValue('--shader-ramp').match(/[\w#\-]+(?:\([^\)]*\))?/gv) ?? [];
                    const [, layerLooks] = Array.mapAccum(drawings, colors, (left: readonly string[], layer) => {
                        const [own, others] = Array.splitAt(left, layer.places.flat().length);
                        return [others, resolveLayer(layer, own, shades, signals, { start, seconds })];
                    });
                    yield* media.setPlaying(!paused);
                    const { works, behind } = surface.draw(painter, delta, {
                        frame: { 'frameValues.box': [box.width, box.height], 'frameValues.bleed': bleed, 'frameValues.presses': presses.length },
                        places: pictures.map((picture) => placePicture(picture, box)),
                        presses: presses.length === 0 ? [[0, 0, 0, 0]] : presses,
                        influence: { params: touch, values: {}, settles: Math.log(STEPS) * (life + duration / (2 * Math.PI * Math.max(1 - bounce, 1 / STEPS))) },
                        layers: layerLooks,
                    });
                    canvas.toggleAttribute('data-drawn', true);
                    return { works: !paused && (works || presses.length > 0 || (flow !== 0 && layerLooks.some(({ goes }) => goes)) || Pacing.isAnimated(canvas)), behind };
                });
                const waits = Effect.succeed({ works: false, behind: false });
                const redrawSignals = Pacing.styleChanges(canvas).pipe(Stream.merge(looks), Stream.merge(media.changes));
                return Stream.fromEffect(Pacing.frames({ ...tier, rate: Math.min(rate, tier.rate) }, redrawSignals, (time, gap) => Effect.flatMap(Ref.get(media.pictureState), ({ complete }) => (complete ? paint(time, gap) : waits))));
            }, Stream.unwrap);
            const forms = Stream.map(changes, ({ form }) => form).pipe(Stream.changes);
            yield* Pacing.playWhileVisible(canvas, forms, play).pipe(Stream.runDrain, Effect.raceFirst(rendering.lost));
        });
        return yield* renderLoop.pipe(Effect.scoped, Effect.forever);
    }).pipe(Effect.orElseSucceed(() => Component.noop)),
);

const makeLayer = <const ShaderProgram extends typeof Program.Type>({ params = {}, records = [], ...rest }: ShaderOptions<(typeof Layer)['~type.make.in'], ShaderProgram>): typeof Layer.Type =>
    Layer.make({ ...rest, params: omitUndefined({ ...params }), records: records.map((row) => omitUndefined({ ...row })) }, { disableChecks: true });

class Shader extends Schema.Opaque<Shader>()(Schema.Struct(fields)) {
    static readonly layer = makeLayer;

    static view<Msg, const ShaderProgram extends typeof Program.Type, const Media extends View.Children<Msg> = []>(h: Pick<Html.Tags<Msg>, 'span' | 'canvas'>, options: ShaderOptions<(typeof Shader)['~type.make.in'], ShaderProgram>, ...media: Media) {
        const { over, influence, fallback, ...first } = Shader.make({ ...options, ...makeLayer<ShaderProgram>(options) }, { disableChecks: true });
        const layers = [first, ...over].map(({ ramp = [[]], ...layer }) => ({ ...layer, ramp }));
        const stirring = influence && {
            ...Influence.params,
            position: [
                { follows: 'pointer-x', from: 0, to: 1 },
                { follows: 'pointer-y', from: 0, to: 1 },
            ] as const,
            presence: { follows: 'pointer-presence', from: 0, to: 1 } as const,
            ...influence,
        };
        const properties = Array.dedupe(['--shader-ramp', '--motion-ambient', ...(stirring === undefined ? [] : ['--presses']), ...listSignals([stirring, first.speed, layers.map(({ params, domain, toneMap, ramp, records }) => [params, domain, toneMap, ramp, records])])]).filter(
            (property) => property !== '--phase' || first.phase === undefined,
        );
        return Decoration.view(h, 'shader', first, {}, [
            h.canvas
                .style({
                    '--shader-fallback': fallback.map(Paint.toCss).join(', '),
                    '--shader-ramp': layers
                        .flatMap(({ ramp }) => ramp.flat())
                        .map(Paint.Stop.toCss)
                        .join(' '),
                    transition: properties.map((property) => `${property} 1ms allow-discrete`).join(', '),
                })
                .onMount(
                    Draw({
                        form: {
                            ...Struct.pick(first, ['rate', 'maxPixelRatio', 'margin', 'bleed']),
                            influence: stirring === undefined ? 0 : Math.ceil(4 / Number.clamp(least(stirring.radius), { minimum: 1 / 64, maximum: least(stirring.ringWidth) })),
                            layers: layers.map(({ program, quality = program.quality, toneMap }) => ({
                                passes: program.passes.map((pass, index) => ({ ...pass, scale: pass.scale * quality, hasMipmaps: pass.hasMipmaps || (index === program.passes.length - 1 && toneMap.halo !== undefined) })),
                                cell: Predicate.isNumber(toneMap.size) && (toneMap.angle ?? 0) === 0 ? toneMap.size : 1,
                                aspect: Predicate.isNumber(toneMap.aspect) ? toneMap.aspect : 1,
                            })),
                        },
                        look: {
                            ...Struct.pick(first, ['speed', 'start']),
                            influence: stirring ?? {},
                            layers: layers.map(({ program, params, domain, toneMap, ramp, records }) => ({
                                params: { ...program.params, ...params },
                                domain: { ...program.domain, ...domain },
                                toneMap: { ...ToneMap.params, ...(program.colored && { knee: 1 }), ...toneMap, screen: ToneMap.screens.indexOf(toneMap.screen ?? 'none') },
                                records: records.map((record) => ({ ...program.record, ...record })),
                                places: ramp.map((row) => row.map(({ position }, place) => position ?? place / Math.max(1, row.length - 1))),
                                ...Struct.pick(program, ['moves', 'settles', 'colored']),
                            })),
                        },
                    }),
                ),
            media.length > 0 && h.span.children(...media),
        ]);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shader };
