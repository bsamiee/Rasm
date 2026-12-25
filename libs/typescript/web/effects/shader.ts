import { Array, Effect, Equal, Number, Option, Predicate, RcRef, Record, Ref, Schema, Stream, Struct } from 'effect';
import { Component, Mount, type View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Decoration } from '#/decoration';
import { Pacing } from '#/pacing';
import { Paint } from '#/paint';
import { Domain } from '#/programs/domain';
import { ToneMap } from '#/programs/tone-map';
import { Quantity } from '#/quantity';
import { RenderingContext } from '#/rendering-context';

// --- [VALUES] --------------------------------------------------------------------------

const SHADES = 256;

// --- [TYPES] ---------------------------------------------------------------------------

const Pair = Schema.Tuple([Quantity, Quantity]);

interface AsSetting extends Struct.Lambda {
    <A>(self: A): Schema.optionalKey<A extends number ? typeof Quantity : typeof Pair>;
    readonly '~lambda.out': Schema.optionalKey<this['~lambda.in'] extends number ? typeof Quantity : typeof Pair>;
}

const settings = Struct.lambda<AsSetting>((value) => Schema.optionalKey(Predicate.isNumber(value) ? Quantity : Pair));

const Settings = Schema.Record(Schema.String, Schema.Union([Quantity, Pair]));

const Values = Schema.Record(Schema.String, Schema.Union([Schema.Finite, Schema.Tuple([Schema.Finite, Schema.Finite])]));

const Program = Schema.Struct({
    params: Values,
    domain: Values,
    record: Values,
    quality: Schema.Finite,
    passes: Schema.Struct({ fragment: Schema.String, scale: Schema.Finite, steps: Schema.Union([Schema.Finite, Schema.Literal('halving')]), initial: Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]), levels: Schema.Boolean }).pipe(Schema.Array),
    fragment: Schema.NullOr(Schema.String),
});

type Chosen<Values> = { readonly [Key in keyof Values]?: Values[Key] extends number ? typeof Quantity.Type : Values[Key] extends readonly number[] ? typeof Pair.Type : (typeof Settings.Type)[string] };

const Options = Schema.Struct({
    ...Decoration.fields,
    program: Program,
    params: Settings.pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    records: Settings.pipe(Schema.Array, Schema.withConstructorDefault(Effect.succeed([]))),
    domain: Schema.Struct(Struct.map(Domain.params, settings)).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    toneMap: Schema.Struct({ ...Struct.map(ToneMap.params, settings), screen: Schema.optionalKey(Schema.Literals(ToneMap.screens)), order: Schema.optionalKey(Schema.Literals([1, 2, 3, 4])) }).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    ramp: Paint.Stop.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray, Schema.optionalKey),
    fallback: Paint.pipe(Schema.Array, Schema.withConstructorDefault(Effect.succeed([]))),
    speed: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    start: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(8))),
    rate: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(60))),
    density: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(2))),
    quality: Schema.optionalKey(Schema.Finite),
    margin: Schema.String.pipe(Schema.withConstructorDefault(Effect.succeed('100px'))),
});

const Scene = Schema.Struct({
    form: Schema.Struct({ ...Struct.pick(Options.fields, ['rate', 'density', 'margin']), ...Struct.pick(Program.fields, ['passes', 'quality']), fragment: Schema.String }),
    look: Schema.Struct({ ...Struct.pick(Options.fields, ['speed', 'start']), drawn: Schema.Struct({ param: Settings, domain: Settings }), finished: Schema.Struct({ param: Settings, domain: Settings }), records: Schema.Array(Settings), places: Quantity.pipe(Schema.Array, Schema.Array), follows: Schema.Boolean }),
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

const pictured = (picture: HTMLImageElement | HTMLVideoElement | HTMLCanvasElement): boolean => (picture instanceof HTMLVideoElement ? picture.readyState >= picture.HAVE_CURRENT_DATA : picture instanceof HTMLCanvasElement || picture.naturalWidth > 0);

const plays = (picture: Element): boolean => picture instanceof HTMLVideoElement && !picture.paused;

const read = (values: typeof Settings.Type, style: CSSStyleDeclaration) => Record.map(values, (value) => (Predicate.isNumber(value) || Predicate.hasProperty(value, 'follows') ? Quantity.read(value, style) : value.map((part) => Quantity.read(part, style))));

const uniforms = (now: Record.ReadonlyRecord<'param' | 'domain', ReturnType<typeof read>>, before: typeof now) => Record.fromEntries(Record.toEntries({ ...now, before: before.param }).flatMap(([group, values]) => Record.toEntries(values).map(([key, value]) => [`${group}Values.${key}`, value] as const)));

const Draw = Mount.make('Shader', { args: Scene }, (canvas: HTMLCanvasElement, { look: first }, changes) =>
    Effect.gen(function* () {
        const shared = yield* RenderingContext;
        const elapsed = yield* Ref.make(0);
        const look = yield* Ref.make(first);
        const looks = Stream.map(changes, (scene) => scene.look).pipe(Stream.tap((next) => Ref.set(look, next)));
        const style = getComputedStyle(canvas);
        const loaded = Stream.mergeAll(
            ['load', 'loadeddata', 'play', 'pause'].map((type) => Stream.fromEventListener(canvas, type, { capture: true })),
            { concurrency: 'unbounded' },
        );

        const play = Effect.fnUntraced(function* (
            { colorSpace, surface }: RenderingContext['Service'] extends RcRef.RcRef<infer Device, unknown> ? Device : never,
            { passes, fragment, ...form }: (typeof Scene.Type)['form'],
            box: { readonly width: number; readonly height: number },
            tier: { readonly rate: number; readonly scale: number },
        ) {
            const ratio = Math.min(devicePixelRatio, form.density) * form.quality * tier.scale;
            const size = { width: Math.max(1, Math.round(box.width * ratio)), height: Math.max(1, Math.round(box.height * ratio)) };
            const painted = yield* surface({ passes, fragment, ...size });
            const painter = yield* Effect.fromNullishOr(canvas.getContext('2d', { colorSpace }));
            const shades = yield* Effect.fromNullishOr(new OffscreenCanvas(SHADES, 1).getContext('2d', { colorSpace }));
            const pictures = () => Array.fromIterable(canvas.querySelectorAll<HTMLImageElement | HTMLVideoElement | HTMLCanvasElement>('img, video, canvas'));
            const upload = (chosen: typeof pictured) => Effect.forEach(pictures(), (picture, index) => (chosen(picture) ? painted.picture(picture, index) : Effect.void), { discard: true });
            const reading = Effect.map(Ref.get(look), ({ drawn, finished, records, places }) => ({
                drawn: Record.map(drawn, (values) => read(values, style)),
                finished: Record.map(finished, (values) => read(values, style)),
                records: records.map((record) => Object.values(read(record, style)).flatMap((value) => (Predicate.isNumber(value) ? [value, 0] : value))),
                places: places.map((row) => row.map((place) => Quantity.read(place, style))),
                colors: style.getPropertyValue('--shader-ramp'),
            }));
            const last = yield* Ref.make(Option.none<Effect.Success<typeof reading>>());
            Object.assign(canvas, size);

            const draw = Effect.fnUntraced(function* (delta: number) {
                const { speed, start } = yield* Ref.get(look);
                const time = yield* Ref.updateAndGet(elapsed, (seconds) => seconds + delta * speed);
                const now = yield* reading;
                const held = yield* Ref.getAndSet(last, Option.some(now));
                const before = Option.getOrElse(held, () => now);
                const changed = (parts: readonly (keyof typeof now)[]) => Option.isNone(held) || !Equal.equals(Struct.pick(before, parts), Struct.pick(now, parts));
                yield* changed(['colors', 'places']) ? painted.ramp(ramped(shades, now.colors.match(/[\w#\-]+(?:\([^\)]*\))?/gv) ?? [], now.places)) : Effect.void;
                yield* changed(['records']) ? painted.records(now.records) : Effect.void;
                yield* upload(plays);
                const frame = { 'frameValues.box': [box.width, box.height], 'frameValues.time': start + time, 'frameValues.delta': delta, 'frameValues.count': now.records.length };
                yield* delta === 0 || painted.evolves || (painted.timed && speed !== 0) || pictures().some(plays) || changed(['drawn', 'finished', 'records', 'places', 'colors'])
                    ? painted.draw(painter, { ...frame, ...uniforms(now.drawn, before.drawn) }, { ...frame, ...uniforms(now.finished, before.finished) })
                    : Effect.void;
                canvas.toggleAttribute('data-drawn', true);
            });

            const wakes = Stream.merge(
                Pacing.restyled(canvas),
                Stream.mapEffect(Stream.prepend(loaded, [undefined]), () => upload(pictured)),
            );
            const rates = Stream.zipLatestWith(looks, wakes, ({ speed, follows }) => Pacing.rate(canvas, painted.evolves || (painted.timed && speed !== 0) || follows || pictures().some(plays) ? Math.min(form.rate, tier.rate) : 0));
            const woken = Stream.zipLatestWith(looks, wakes, () => 0);
            return Stream.mapEffect(Stream.merge(woken, rates.pipe(Stream.changes, Stream.switchMap(Pacing.frames))), draw);
        }, Stream.unwrap);

        const forms = Stream.map(changes, ({ form }) => form).pipe(Stream.changes);
        const attached = Effect.gen(function* () {
            const rendering = yield* RcRef.get(shared);
            yield* Pacing.whileSeen(canvas, forms, (form, box, tier) => play(rendering, form, box, tier)).pipe(Stream.runDrain, Effect.raceFirst(rendering.lost));
        });
        return yield* attached.pipe(Effect.scoped, Effect.forever);
    }).pipe(Effect.orElseSucceed(() => Component.noop)),
);

const Shader = Object.assign(Options, {
    view: <Msg, const Drawn extends typeof Program.Type, const Media extends View.Children<Msg> = []>(
        h: Pick<Html.Tags<Msg>, 'span' | 'canvas'>,
        { params: chosen = {}, records: rows = [], ...options }: Omit<(typeof Options)['~type.make.in'], 'program' | 'params' | 'records'> & { readonly program: Drawn; readonly params?: Chosen<Drawn['params']>; readonly records?: readonly Chosen<Drawn['record']>[] },
        ...media: Media
    ) => {
        const { program, params, records, domain, toneMap, ramp = [[]], fallback, quality = program.quality, ...drawn } = Options.make({ ...options, params: given({ ...chosen }), records: rows.map((row) => given({ ...row })) }, { disableChecks: true });
        const toned = program.fragment === null;
        const drawing = { param: { ...program.params, ...params }, domain: { ...program.domain, ...domain } };
        return Decoration.view(h, 'shader', drawn, {}, [
            h.canvas
                .style({ '--shader-fallback': fallback.map(Paint.toCss).join(', '), '--shader-ramp': ramp.flat().map(Paint.Stop.toCss).join(' ') })
                .onMount(
                    Draw({
                        form: {
                            ...Struct.pick(drawn, ['rate', 'density', 'margin']),
                            passes: program.passes.map(({ scale, levels, ...pass }, index) => ({ ...pass, scale: toned ? scale * quality : scale, levels: levels || (toned && index === program.passes.length - 1 && toneMap.halo !== undefined) })),
                            quality: toned ? 1 : quality,
                            fragment: program.fragment ?? ToneMap.fragment,
                        },
                        look: {
                            ...Struct.pick(drawn, ['speed', 'start']),
                            drawn: drawing,
                            finished: toned ? { param: { ...ToneMap.params, ...toneMap, screen: ToneMap.screens.indexOf(toneMap.screen ?? 'none') }, domain: Domain.params } : drawing,
                            records: records.map((record) => ({ ...program.record, ...record })),
                            places: ramp.map((row) => row.map(({ at }, index) => at ?? index / Math.max(1, row.length - 1))),
                            follows: Quantity.follows([params, domain, toneMap, ramp, records]),
                        },
                    }),
                )
                .children(...media),
        ]);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shader };
