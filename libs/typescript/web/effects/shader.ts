import { Array, Cause, Duration, Effect, Function, Match, Number, Option, Predicate, RcRef, Record, Ref, Schema, Stream, String, Struct } from 'effect';
import { Component, Mount, type View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Decoration } from '#/decoration';
import { Pacing } from '#/pacing';
import { Paint } from '#/paint';
import { Domain } from '#/programs/domain';
import { Influence } from '#/programs/influence';
import { ToneMap } from '#/programs/tone-map';
import { Quantity } from '#/quantity';
import { RenderingContext } from '#/rendering-context';

// --- [VALUES] --------------------------------------------------------------------------

const SHADES = 256;

const FAINTEST = 1 / 255;

// --- [TYPES] ---------------------------------------------------------------------------

const Pair = Schema.Tuple([Quantity, Quantity]);

interface AsSetting extends Struct.Lambda {
    <A>(self: A): Schema.optionalKey<A extends number ? typeof Quantity : typeof Pair>;
    readonly '~lambda.out': Schema.optionalKey<this['~lambda.in'] extends number ? typeof Quantity : typeof Pair>;
}

const settings = Struct.lambda<AsSetting>((value) => Schema.optionalKey(Predicate.isNumber(value) ? Quantity : Pair));

const Settings = Schema.Record(Schema.String, Schema.Union([Quantity, Pair]));

const Values = Schema.Record(Schema.String, Schema.Union([Schema.Finite, Schema.Tuple([Schema.Finite, Schema.Finite])]));

const Pass = Schema.Struct({ fragment: Schema.String, scale: Schema.Finite, across: Schema.Finite, steps: Schema.Union([Schema.Finite, Schema.Literal('halving')]), rate: Schema.Finite, initial: Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]), levels: Schema.Boolean });

const Program = Schema.Struct({ params: Values, domain: Values, record: Values, moves: Schema.NullOr(Schema.Array(Schema.String)), settles: Schema.Finite, quality: Schema.Finite, colored: Schema.Boolean, passes: Schema.Array(Pass) });

type Chosen<Values> = { readonly [Key in keyof Values]?: Values[Key] extends number ? typeof Quantity.Type : Values[Key] extends readonly number[] ? typeof Pair.Type : (typeof Settings.Type)[string] };

const Layer = Schema.Struct({
    program: Program,
    params: Settings.pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    records: Settings.pipe(Schema.Array, Schema.withConstructorDefault(Effect.succeed([]))),
    domain: Schema.Struct(Struct.map(Domain.params, settings)).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    toneMap: Schema.Struct({ ...Struct.map(Struct.omit(ToneMap.params, ['colored', 'over', 'beneath', 'screen', 'order']), settings), screen: Schema.optionalKey(Schema.Literals(ToneMap.screens)), order: Schema.optionalKey(Schema.Literals([1, 2, 3, 4])) }).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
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
    density: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(2))),
    margin: Schema.String.pipe(Schema.withConstructorDefault(Effect.succeed('100px'))),
};

const Scene = Schema.Struct({
    form: Schema.Struct({ ...Struct.pick(fields, ['rate', 'density', 'margin', 'bleed']), influence: Schema.Finite, layers: Schema.Struct({ passes: Schema.Array(Pass), cell: Schema.Finite, aspect: Schema.Finite }).pipe(Schema.Array) }),
    look: Schema.Struct({
        ...Struct.pick(fields, ['speed', 'start']),
        influence: Settings,
        layers: Schema.Struct({ params: Settings, domain: Settings, toneMap: Settings, records: Schema.Array(Settings), places: Quantity.pipe(Schema.Array, Schema.Array), moves: Schema.NullOr(Schema.Array(Schema.String)), settles: Schema.Finite }).pipe(Schema.Array),
    }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const mixed = (stops: readonly { readonly at: number; readonly color: string }[], at: number): string => {
    const index = stops.findLastIndex((stop) => stop.at <= at);
    const { [Math.max(index, 0)]: from = { at: 0, color: 'transparent' }, [index + 1]: to = from } = stops;
    return `color-mix(in oklab, ${to.color} ${100 * Number.clamp((at - from.at) / (to.at - from.at) || 0, { minimum: 0, maximum: 1 })}%, ${from.color})`;
};

const ramped = (painter: OffscreenCanvasRenderingContext2D, colors: readonly string[], places: readonly (readonly number[])[]): OffscreenCanvas => {
    const [, rows] = Array.mapAccum(places, 0, (from, row) => [from + row.length, row.map((at, index) => ({ at, color: colors[from + index] ?? 'transparent' }))]);
    Object.assign(painter.canvas, { height: places.length });
    rows.forEach((stops, row) => {
        Array.makeBy(SHADES, (shade) => Object.assign(painter, { fillStyle: mixed(stops, shade / (SHADES - 1)) }).fillRect(shade, row, 1, 1));
    });
    return painter.canvas;
};

const given = (values: Record.ReadonlyRecord<string, (typeof Settings.Type)[string] | undefined>): typeof Settings.Type => Record.filter(values, Predicate.isNotUndefined);

const measured = (picture: HTMLImageElement | HTMLVideoElement | HTMLCanvasElement): readonly [width: number, height: number] =>
    Match.value(picture).pipe(
        Match.when(Match.instanceOf(HTMLVideoElement), ({ readyState, HAVE_CURRENT_DATA, videoWidth, videoHeight }) => (readyState < HAVE_CURRENT_DATA ? ([0, 0] as const) : ([videoWidth, videoHeight] as const))),
        Match.when(Match.instanceOf(HTMLImageElement), ({ naturalWidth, naturalHeight }) => [naturalWidth, naturalHeight] as const),
        Match.orElse(({ width, height }) => [width, height] as const),
    );

const placed = (picture: Parameters<typeof measured>[0], box: { readonly width: number; readonly height: number }): readonly [x: number, y: number, width: number, height: number] => {
    const { objectFit, objectPosition } = getComputedStyle(picture);
    const [width, height] = measured(picture);
    const across = box.width / width;
    const along = box.height / height;
    const contain = Math.min(across, along);
    const cover = Math.max(across, along);
    const [wide, high] = Record.get<string, readonly [number, number]>({ contain: [contain, contain], cover: [cover, cover], none: [1, 1], 'scale-down': [Math.min(contain, 1), Math.min(contain, 1)] }, objectFit).pipe(Option.getOrElse(() => [across, along] as const));
    const drawn = [width * wide, height * high] as const;
    const [left = 0, top = 0] = objectPosition.split(' ').map((place, axis) => {
        const free = axis === 0 ? box.width - drawn[0] : box.height - drawn[1];
        return String.endsWith('%')(place) ? (free * globalThis.Number.parseFloat(place)) / 100 : globalThis.Number.parseFloat(place);
    });
    return [left / box.width, 1 - (top + drawn[1]) / box.height, drawn[0] / box.width, drawn[1] / box.height];
};

const isSingle = (value: (typeof Settings.Type)[string]): value is typeof Quantity.Type => Predicate.isNumber(value) || Predicate.hasProperty(value, 'follows');

const read = (values: typeof Settings.Type, style: CSSStyleDeclaration) => Record.map(values, (value) => (isSingle(value) ? Quantity.read(value, style) : value.map((part) => Quantity.read(part, style))));

const least = (value: typeof Quantity.Type): number => (Predicate.isNumber(value) ? value : Math.min(value.from, value.to));

const followed = (value: unknown): readonly string[] => (Predicate.isObjectOrArray(value) ? Object.entries<unknown>(value).flatMap(([key, held]) => (key === 'follows' && Predicate.isString(held) ? [held.startsWith('--') ? held : `--${held}`] : followed(held))) : []);

const Draw = Mount.make('Shader', { args: Scene }, (canvas: HTMLCanvasElement, { look: first }, changes) =>
    Effect.gen(function* () {
        const shared = yield* RenderingContext;
        const elapsed = yield* Ref.make(0);
        const look = yield* Ref.make(first);
        const looks = Stream.map(changes, (scene) => scene.look).pipe(Stream.tap((next) => Ref.set(look, next)));
        const style = getComputedStyle(canvas);
        const signals = getComputedStyle(canvas.parentElement ?? canvas);
        const host = canvas.closest('[data-effect]')?.parentElement ?? canvas;
        const holder = canvas.nextElementSibling;
        const found = () => Array.fromIterable(holder?.querySelectorAll<Parameters<typeof measured>[0]>('img, video, canvas') ?? host.querySelectorAll<Parameters<typeof measured>[0]>(':scope > :is(img, video), :scope > picture > img'));
        const loads = ['load', 'loadeddata'].map((type) => Stream.fromEventListener(host, type, { capture: true }));
        const attached = Effect.gen(function* () {
            const rendering = yield* RcRef.get(shared);
            const play = Effect.fnUntraced(function* ({ influence, layers, bleed, density, rate }: (typeof Scene.Type)['form'], box: { readonly width: number; readonly height: number; readonly ratio: number }, tier: { readonly rate: number; readonly scale: number }, slow: Effect.Effect<void>) {
                const ratio = Math.min(box.ratio, density) * tier.scale;
                const painted = yield* rendering.surface({
                    influence: influence > 0 ? Influence.passes.map((pass) => ({ ...pass, across: influence })) : [],
                    layers: layers.map(({ passes, cell, aspect }) => passes.map((pass, index) => (cell > 1 && index === passes.length - 1 && pass.across === 0 ? { ...pass, cells: [Math.max(1, Math.round(cell * ratio)), Math.max(1, Math.round(cell * aspect * ratio))] as const } : pass))),
                    width: Math.max(1, Math.round(box.width * ratio)),
                    height: Math.max(1, Math.round(box.height * ratio)),
                });
                const painter = yield* Effect.fromNullishOr(canvas.getContext('2d', { colorSpace: rendering.colorSpace }));
                const shades = yield* Effect.fromNullishOr(new OffscreenCanvas(SHADES, 1).getContext('2d', { colorSpace: rendering.colorSpace }));
                const media = yield* Ref.make<{ readonly pictures: ReturnType<typeof found>; readonly complete: boolean }>({ pictures: [], complete: !painted.reads(0) });
                const pace = yield* Ref.make({ spent: 0, late: 0, drawn: 0 });
                const running = Effect.fnUntraced(function* (runs: boolean) {
                    const { pictures } = yield* Ref.get(media);
                    yield* Effect.forEach(
                        pictures.filter((picture) => picture instanceof HTMLVideoElement).filter((video) => video.autoplay && holder?.contains(video) === true && (video.paused || video.currentTime === 0) === runs),
                        (video) => (runs ? Effect.ignore(Effect.tryPromise({ try: () => video.play(), catch: (error) => new Cause.UnknownError(error) })) : Effect.sync(() => video.pause())),
                        { discard: true },
                    );
                });
                yield* Effect.addFinalizer(() => running(false));

                const upload = Effect.gen(function* () {
                    const pictures = found();
                    const taken = yield* Effect.forEach(pictures, (picture, index) => (painted.reads(index) && measured(picture)[0] > 0 ? Effect.isSuccess(painted.picture(picture, index)) : Effect.succeed(!painted.reads(index))));
                    yield* Ref.set(media, { pictures, complete: taken.every(Function.identity) && (taken.length > 0 || !painted.reads(0)) });
                });
                const pictured = Stream.mergeAll(loads, { concurrency: 'unbounded' }).pipe(
                    Stream.map(Function.constVoid),
                    Stream.prepend([undefined]),
                    Stream.switchMap(() =>
                        Stream.mergeAll(
                            found()
                                .filter((picture) => picture instanceof HTMLVideoElement)
                                .map((video) => Pacing.presented(video)),
                            { concurrency: 'unbounded' },
                        ).pipe(Stream.map(Function.constVoid), Stream.prepend([undefined])),
                    ),
                    Stream.mapEffect(() => upload),
                );

                const paint = Effect.fnUntraced(function* (time: number, gap: number) {
                    const { pictures } = yield* Ref.get(media);
                    const { start, speed, influence: stirring, layers: drawings } = yield* Ref.get(look);
                    const paused = signals.getPropertyValue('--motion-ambient').trim() === 'paused';
                    const flow = Quantity.read(speed, signals);
                    const delta = paused ? 0 : gap;
                    const seconds = yield* Ref.updateAndGet(elapsed, (before) => before + delta * flow);
                    const touch = read(stirring, signals);
                    const { life = 0, duration = 0, bounce = 0, ringLife = 0 } = Record.filter(touch, Predicate.isNumber);
                    const presses = Array.chunksOf(signals.getPropertyValue('--presses').split(' ').map(globalThis.Number), 5).flatMap(([x, y = 0, began = 0, ended = 0, strength = 0]) => {
                        const age = time / 1000 - began;
                        return strength > 0 && age <= ringLife ? [[(x + 1) / 2, (y + 1) / 2, age, ended < 0 ? -1 : time / 1000 - ended, strength, 0, 0, 0]] : [];
                    });
                    const colors = style.getPropertyValue('--shader-ramp').match(/[\w#\-]+(?:\([^\)]*\))?/gv) ?? [];
                    const [, shown] = Array.mapAccum(drawings, 0, (from, layer) => {
                        const params = read(layer.params, signals);
                        const domain = read(layer.domain, signals);
                        const toneMap = read(layer.toneMap, signals);
                        const places = layer.places.map((row) => row.map((place) => Quantity.read(place, signals)));
                        const own = colors.slice(from, from + places.flat().length);
                        const moves = layer.moves === null || [...layer.moves.flatMap((name) => params[name] ?? 0), Number.multiply(globalThis.Number(domain['warp']), globalThis.Number(domain['warpSpeed']))].some((value) => value !== 0);
                        const grainRate = globalThis.Number(toneMap['grainRate']);
                        return [
                            from + own.length,
                            {
                                params,
                                values: { ...Record.mapKeys(domain, (name) => `domainValues.${name}`), 'frameValues.time': moves ? start + seconds : start, 'frameValues.count': layer.records.length },
                                settles: layer.settles,
                                goes: flow !== 0 && (moves || grainRate > 0),
                                finish: { params: toneMap, beat: Math.floor(seconds * grainRate) },
                                ramp: { content: { own, places }, paint: () => ramped(shades, own, places) },
                                records: layer.records.map((record) => Object.values(read(record, signals)).flatMap((value) => (Predicate.isNumber(value) ? [value, 0] : value))),
                            },
                        ];
                    });
                    yield* running(!paused);
                    const [spent, { works, behind }] = yield* Effect.timed(
                        painted.draw(painter, delta, {
                            frame: { 'frameValues.box': [box.width, box.height], 'frameValues.bleed': bleed, 'frameValues.presses': presses.length },
                            places: pictures.map((picture) => placed(picture, box)),
                            presses: presses.length === 0 ? [[0, 0, 0, 0]] : presses,
                            influence: { params: touch, values: {}, settles: Math.log(1 / FAINTEST) * (life + duration / (2 * Math.PI * Math.max(1 - bounce, FAINTEST))) },
                            layers: shown,
                        }),
                    );
                    canvas.toggleAttribute('data-drawn', true);
                    const late = globalThis.Number(gap > 0 && (behind || Duration.toSeconds(spent) * 2 > gap));
                    const tally = yield* Ref.updateAndGet(pace, (before) => (before.spent > 1 ? { spent: gap, late, drawn: 1 } : { spent: before.spent + gap, late: before.late + late, drawn: before.drawn + 1 }));
                    yield* tally.spent > 1 && tally.late * 2 > tally.drawn ? slow : Effect.void;
                    return !paused && (works || presses.length > 0 || shown.some(({ goes }) => goes) || Pacing.animated(canvas));
                });

                const wakes = Pacing.restyled(canvas).pipe(Stream.merge(looks), Stream.merge(pictured));
                return Stream.fromEffect(Pacing.frames(Math.min(rate, tier.rate), wakes, (time, gap) => Effect.flatMap(Ref.get(media), ({ complete }) => (complete ? paint(time, gap) : Effect.succeed(false)))));
            }, Stream.unwrap);
            const forms = Stream.map(changes, ({ form }) => form).pipe(Stream.changes);
            yield* Pacing.whileSeen(canvas, forms, play).pipe(Stream.runDrain, Effect.raceFirst(rendering.lost));
        });
        return yield* attached.pipe(Effect.scoped, Effect.forever);
    }).pipe(Effect.orElseSucceed(() => Component.noop)),
);

const layered = <const Drawn extends typeof Program.Type>({ params = {}, records = [], ...rest }: Omit<(typeof Layer)['~type.make.in'], 'program' | 'params' | 'records'> & { readonly program: Drawn; readonly params?: Chosen<Drawn['params']>; readonly records?: readonly Chosen<Drawn['record']>[] }): typeof Layer.Type =>
    Layer.make({ ...rest, params: given({ ...params }), records: records.map((row) => given({ ...row })) }, { disableChecks: true });

class Shader extends Schema.Opaque<Shader>()(Schema.Struct(fields)) {
    static readonly layer = layered;

    static view<Msg, const Drawn extends typeof Program.Type, const Media extends View.Children<Msg> = []>(
        h: Pick<Html.Tags<Msg>, 'span' | 'canvas'>,
        options: Omit<(typeof Shader)['~type.make.in'], 'program' | 'params' | 'records'> & { readonly program: Drawn; readonly params?: Chosen<Drawn['params']>; readonly records?: readonly Chosen<Drawn['record']>[] },
        ...media: Media
    ) {
        const own = layered<Drawn>(options);
        const { over, influence, fallback, ...drawn } = Shader.make({ ...Struct.omit(options, ['params', 'records']), program: own.program }, { disableChecks: true });
        const layers = [own, ...over].map(({ program, ramp = [[]], quality = program.quality, ...layer }, index) => ({ ...layer, program, ramp, quality, index }));
        const stirring = influence && {
            ...Influence.params,
            at: [
                { follows: 'pointer-x', from: 0, to: 1 },
                { follows: 'pointer-y', from: 0, to: 1 },
            ] as const,
            presence: { follows: 'pointer-present', from: 0, to: 1 } as const,
            ...influence,
        };
        const properties = Array.dedupe(['--shader-ramp', '--motion-ambient', ...(stirring === undefined ? [] : ['--presses']), ...followed([stirring, drawn.speed, layers.map(({ params, domain, toneMap, ramp, records }) => [params, domain, toneMap, ramp, records])])]).filter((property) => property !== '--phase' || drawn.phase === undefined);
        return Decoration.view(h, 'shader', drawn, {}, [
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
                            ...Struct.pick(drawn, ['rate', 'density', 'margin', 'bleed']),
                            influence: stirring === undefined ? 0 : Math.ceil(4 / Number.clamp(least(stirring.radius), { minimum: 1 / 64, maximum: least(stirring.ringWidth) })),
                            layers: layers.map(({ program, quality, toneMap }) => ({
                                passes: program.passes.map((pass, index) => ({ ...pass, scale: pass.scale * quality, levels: pass.levels || (index === program.passes.length - 1 && toneMap.halo !== undefined) })),
                                cell: Predicate.isNumber(toneMap.size) && (toneMap.angle ?? 0) === 0 ? toneMap.size : 1,
                                aspect: Predicate.isNumber(toneMap.aspect) ? toneMap.aspect : 1,
                            })),
                        },
                        look: {
                            ...Struct.pick(drawn, ['speed', 'start']),
                            influence: stirring ?? {},
                            layers: layers.map(({ program, params, domain, toneMap, ramp, records, index }) => ({
                                params: { ...program.params, ...params },
                                domain: { ...program.domain, ...domain },
                                toneMap: { ...ToneMap.params, ...(program.colored && { knee: 1 }), ...toneMap, screen: ToneMap.screens.indexOf(toneMap.screen ?? 'none'), colored: globalThis.Number(program.colored), over: globalThis.Number(index > 0), beneath: globalThis.Number(index < over.length) },
                                records: records.map((record) => ({ ...program.record, ...record })),
                                places: ramp.map((row) => row.map(({ at }, place) => at ?? place / Math.max(1, row.length - 1))),
                                ...Struct.pick(program, ['moves', 'settles']),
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
