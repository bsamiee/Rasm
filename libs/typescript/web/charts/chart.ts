import { translate } from '@rasm/intl/translate';
import { Move } from '@rasm/web-interaction/pointer/move';
import { resolveFocusPresentation, resolveMarkStateScene } from '@tanstack/charts/cursor/host';
import type { ChartDefinition, ChartFocusState, ChartPoint, ChartScene, ChartValue } from '@tanstack/charts/types';
import { Array, DateTime, Effect, Equal, Function, Number, Option, Predicate, Queue, Record, Schema, SchemaGetter, Stream, Struct, UndefinedOr } from 'effect';
import { Command, Renderer, Subscription, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlKeyboard, HtmlSubscription } from 'effect/ui/html';
import { ChartControl } from '#/control';
import { ChartInspection } from '#/inspection';
import { LiveWindow } from '#/live-window';
import { ChartProvider } from '#/provider';
import { compileScene } from '#/scene/compile';
import { Drawing } from '#/scene/draw';
import { measureText } from '#/scene/measure';
import { SceneRaster } from '#/scene/raster';
import { SceneSeries } from '#/scene/series';
import { textOf } from '#/scene/text';
import { ChartSound } from '#/sound';

// --- [VALUES] --------------------------------------------------------------------------

const KEYS = ['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown', 'Home', 'End'] as const;

const PANS: Record.ReadonlyRecord<string, { readonly x: number; readonly y: number }> = { ArrowLeft: { x: 1, y: 0 }, ArrowRight: { x: -1, y: 0 }, ArrowUp: { x: 0, y: 1 }, ArrowDown: { x: 0, y: -1 } };

const STILL: ReturnType<LiveWindow<never>['frame']> = { x: [DateTime.toDateUtc(DateTime.makeUnsafe(0)), DateTime.toDateUtc(DateTime.makeUnsafe(0))], y: [0, 0], rows: [], latest: {}, extensions: new Set() };

const MOVING = 4;

const STEPS = { '+': 1, '=': 1, '-': -1 } as const;

const Marks = Renderer.ref<HTMLDivElement>('ChartMarks');

const localize = translate(
    'en',
    { missing: 'No data', loading: 'Loading', listen: 'Listen', pause: 'Pause updates', resume: 'Resume updates', table: 'Data table', series: 'Series', rising: 'rising', falling: 'falling' },
    {
        ar: { missing: 'لا توجد بيانات', listen: 'استماع', loading: 'جارٍ التحميل', pause: 'إيقاف التحديث', resume: 'متابعة التحديث', table: 'جدول البيانات', series: 'السلاسل', rising: 'في ارتفاع', falling: 'في انخفاض' },
        fa: { missing: 'بدون داده', listen: 'شنیدن', loading: 'در حال بارگذاری', pause: 'توقف به‌روزرسانی', resume: 'ادامه به‌روزرسانی', table: 'جدول داده‌ها', series: 'سری‌ها', rising: 'رو به افزایش', falling: 'رو به کاهش' },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

type Environment = (typeof ChartProvider.Environment)['Type'];

const Size = Schema.Struct({ width: Schema.Finite, height: Schema.Finite });

const Layout = Schema.Struct({ ...Size.fields, font: Schema.optionalKey(Schema.String) });

const Options = {
    label: Schema.String,
    description: Schema.optionalKey(Schema.String),
    size: Schema.optionalKey(Size),
    inspected: ChartInspection.Target.pipe(Schema.NullOr, Schema.optionalKey),
    selection: Schema.optionalKey(ChartInspection.Interval),
    hidden: Schema.optionalKey(Schema.Array(Schema.String)),
    brush: Schema.optionalKey(ChartInspection.Axes),
    zoom: Schema.optionalKey(Schema.Struct({ axes: ChartInspection.Axes, wheelSpeed: Schema.optionalKey(Schema.Finite), step: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(1))) })),
    paused: Schema.optionalKey(Schema.Boolean),
    pending: Schema.optionalKey(Schema.Boolean),
};

const State = Schema.Struct({
    layout: Layout,
    changes: Schema.Int,
    opened: Schema.Int,
    zooming: Schema.Boolean,
    pointer: Schema.NullOr(ChartInspection.Position),
    inspected: Schema.NullOr(ChartInspection.Target),
    source: Schema.Literals(['pointer', 'keyboard']),
    pinned: Schema.Boolean,
    emphasis: Schema.NullOr(Schema.String),
    drag: Schema.NullOr(Schema.Struct({ from: ChartInspection.Position, to: ChartInspection.Position })),
    live: Schema.Option(LiveWindow.State),
    paused: Schema.Boolean,
    vector: Schema.Boolean,
    sounding: Schema.Boolean,
    isOnScreen: Schema.Boolean,
    isTableOpen: Schema.Boolean,
});

const messages = {
    ...ChartControl.messages,
    ...SceneRaster.messages,
    Paused: { paused: Schema.Boolean },
    PressedKey: { key: Schema.Literals(KEYS), shift: Schema.Boolean },
    Magnified: { steps: Schema.Finite },
    Committed: {},
    Cleared: {},
    Listened: {},
    Silenced: {},
    Focused: { visible: Schema.Boolean },
    Toggled: { series: Schema.String },
    Emphasized: { series: Schema.NullOr(Schema.String) },
    ToggledTable: { open: Schema.Boolean },
    Ticked: { time: Schema.Finite },
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const asPart = (part: string, ...kinds: readonly string[]): Readonly<Record<string, string>> => ({ part: [...kinds, part, `Chart-${part}`].join(' ') });

const frames = (interval: number) =>
    HtmlSubscription.AnimationFrames.pipe(
        Effect.map(({ now, listen }) =>
            Stream.callback<number>((queue) =>
                Effect.acquireRelease(
                    Effect.sync(() =>
                        listen((time) => {
                            Queue.offerUnsafe(queue, time);
                        }),
                    ),
                    (stop) => Effect.sync(stop),
                ),
            ).pipe(Stream.mapAccum(now, (last, time) => (time - last < interval ? [last, []] : [time, [time]]))),
        ),
        Stream.unwrap,
    );

const openingOf = ({ scales, chart, width, height }: Pick<ChartScene, 'scales' | 'chart' | 'width' | 'height'>, measure: 'x' | 'y') => {
    const edges = { x: { low: chart.x, high: chart.x + chart.width, whole: width }, y: { low: chart.y, high: chart.y + chart.height, whole: height } };
    const share = (axis: 'x' | 'y', value: ChartValue | undefined, otherwise: 'low' | 'high') => {
        const { [otherwise]: end, low, high, whole } = edges[axis];
        const position = value === undefined ? end : (scales[axis]?.map(value) ?? end);
        return Number.round((globalThis.Number.isFinite(position) ? Number.clamp(position, { minimum: low, maximum: high }) : end) / whole, 4);
    };
    const { domain = [], type = 'none' } = scales[measure] ?? {};
    const along = measure === 'x' ? 'y' : 'x';
    const baseline = share(measure, domain.some(Predicate.isNumber) ? 0 : domain[0], measure === 'x' ? 'low' : 'high');
    return type === 'none' ? { 'data-enter-axis': 'radius' } : { 'data-enter-axis': measure, style: `--chart-from:${baseline};--chart-start:${Math.round(share(along, scales[along]?.domain[0], 'low'))}` };
};

const linesOf = <D, X extends ChartValue, Y extends ChartValue>({ scene: { chart, points }, series, inspection: { axis, stops } }: { readonly scene: ChartScene<D, X, Y>; readonly series: Pick<SceneSeries, 'nameOf'>; readonly inspection: Pick<ChartInspection<D, X, Y>, 'axis' | 'stops'> }) => {
    const sides = { x: (x: number) => (x - chart.x) / chart.width, y: (y: number) => 1 - (y - chart.y) / chart.height };
    const across = axis === 'x' ? 'y' : 'x';
    return Array.dedupe(points.map((point) => series.nameOf(point))).map((name) =>
        stops.map((stop) => {
            const held = stop.points.find((point) => series.nameOf(point) === name);
            return { across: sides[axis](stop[axis]), up: held === undefined ? null : sides[across](held[across]) };
        }),
    );
};

const chart = <Data extends object, D, X extends ChartValue, Y extends ChartValue, Row = never>({
    name,
    data,
    definition,
    feed,
    recede = false,
    title,
    value,
    series: nameOf = Function.identity,
}: {
    readonly name: string;
    readonly data: Schema.Codec<Data, unknown>;
    readonly definition: (data: Data, environment: Environment, frame: [Row] extends [never] ? object : ReturnType<LiveWindow<Row>['frame']>) => ChartDefinition<D, X, Y>;
    readonly feed?: (data: Data) => ConstructorParameters<typeof LiveWindow<Row>>[0];
    readonly recede?: boolean;
    readonly title?: (point: ChartPoint<D, X, Y>, environment: Environment) => string;
    readonly value?: (point: ChartPoint<D, X, Y>, environment: Environment) => string;
    readonly series?: (key: string, environment: Environment) => string;
}) => {
    const Point = Schema.declare((input): input is ChartPoint<D, X, Y> => Predicate.hasProperty(input, 'datumIndex'));
    const Events = UiSchema.TaggedEnum({
        Inspected: { value: Schema.NullOr(ChartInspection.Value), points: Schema.Array(Point) },
        Picked: { points: Schema.Array(Point) },
        Toggled: { series: Schema.String },
        Paused: { paused: Schema.Boolean },
        Brushed: { interval: ChartInspection.Interval },
        Zoomed: { interval: ChartInspection.Interval },
    });
    const Props = Schema.Struct({ data: data.pipe(Schema.encodeTo(Schema.Null, { decode: SchemaGetter.forbidden(() => 'rows come from the page'), encode: SchemaGetter.succeed(null) })), ...Options });
    const Drawn = Schema.Struct({ rows: data, hidden: Schema.optionalKey(Schema.Array(Schema.String)) });
    const Model = Schema.Struct({ ...State.fields, leaving: Schema.Option(Drawn), held: Schema.Option(data) });
    const Message = UiSchema.TaggedEnum({ ...messages, Changed: { previous: Drawn }, FadedOut: { change: Schema.Int } });

    const liveOf = Function.memoize((rows: Data) => Option.map(Option.fromUndefinedOr(feed), (rowsOf) => new LiveWindow(rowsOf(rows))));

    const compile = Function.memoize((environment: Environment) =>
        Function.memoize((rows: Data) =>
            Function.memoize(({ width, height, font }: typeof Layout.Type) => {
                const layout = { width, height, ...(font !== undefined && { measureText: measureText(font) }) };
                return Function.memoize((live: Option.Option<typeof LiveWindow.State.Type>) => {
                    const frame = Option.getOrElse(
                        Option.zipWith(liveOf(rows), live, (window, state) => window.frame(state)),
                        () => STILL,
                    );
                    const draw = (hidden: readonly string[]) => {
                        const compiled = compileScene(definition(rows, environment, frame), layout, environment, { hidden, live: Option.isSome(live) });
                        return { ...compiled, latest: Record.filter(frame.latest, (_last, key) => !hidden.includes(key)), inspection: new ChartInspection(compiled.scene, compiled.definition, { extensions: frame.extensions, positions: compiled.positions }) };
                    };
                    const drawings = new Map<string, ReturnType<typeof draw>>();
                    return (hidden: readonly string[] = []) => drawings.getOrInsertComputed(hidden.join('\n'), () => draw(hidden));
                });
            }),
        ),
    );
    const unbounded = Function.memoize((environment: Environment) => ({ ...environment, markBudget: Number.Number.POSITIVE_INFINITY }));
    const compiledFor = ({ props, model, reads }: { readonly props: typeof Props.Type; readonly model: typeof Model.Type; readonly reads: { readonly environment: Environment } }) => {
        const compileOf = compile(model.vector ? unbounded(reads.environment) : reads.environment);
        const compiled = compileOf(Option.getOrElse(model.held, () => props.data))(model.layout)(model.live)(props.hidden);
        const leaving = Option.map(model.leaving, ({ rows, hidden }) => compileOf(rows)(model.layout)(model.live)(hidden));
        const target = props.inspected === undefined ? model.inspected : props.inspected;
        return { ...compiled, leaving, target, reading: Option.flatMap(Option.fromNullOr(target), (at) => compiled.inspection.locate(at)) };
    };

    return Html.component({ name, props: Props, model: Model, message: Message, events: Events, reads: { environment: { provider: ChartProvider } } }).make({
        onPropsChange: ({ data: rows, hidden }, { data: previous, hidden: before }) => (rows === previous && Equal.equals(hidden, before) ? undefined : Message.Changed({ previous: { rows: previous, ...(before !== undefined && { hidden: before }) } })),
        init: ({ props }) =>
            ({
                layout: props.size ?? { width: 640, height: 320 },
                changes: 0,
                opened: 0,
                zooming: false,
                leaving: Option.none(),
                held: Option.none(),
                pointer: null,
                inspected: null,
                source: 'pointer',
                pinned: false,
                emphasis: null,
                drag: null,
                live: Option.map(liveOf(props.data), (window) => window.start()),
                paused: false,
                vector: false,
                sounding: false,
                isOnScreen: true,
                isTableOpen: false,
            }) as const,
        subscriptions: ({ model: { live, layout, paused, isOnScreen }, props }) =>
            live.pipe(
                Option.filter(({ pace }) => isOnScreen && !(pace === 'resting' && (props.paused ?? paused))),
                Option.map(({ pace, span }) => Subscription.make('ChartFrames', (props.paused ?? paused) ? 0 : { moving: 0, resting: 0, scrolling: Math.exp(span.to) / layout.width / devicePixelRatio, stepping: 1000 }[pace], (interval) => frames(interval).pipe(Stream.map((time) => Message.Ticked({ time }))))),
                Option.toArray,
            ),
        update: ($, message) => {
            const { scene, inspection, target: inspected, reading } = compiledFor($);
            const { brush, selection = {}, zoom } = $.props;
            const { step = 1.25 } = zoom ?? {};
            const show = (next: typeof reading, { source = 'pointer', pinned = false }: Partial<Pick<typeof Model.Type, 'source' | 'pinned'>> = {}) => {
                const points = Option.match(next, { onNone: () => [], onSome: (found) => found.points });
                const target = Option.match(next, { onNone: () => null, onSome: (found) => ({ value: found.value, ...Record.getSomes({ key: Option.map(Array.head(points), ({ key }) => key) }) }) });
                const moved = Equal.equals(target, inspected) ? $.evolve({ pinned, source }) : $.evolve({ inspected: target, pinned, source }).emit(Events.Inspected({ value: target?.value ?? null, points }));
                return pinned ? moved.emit(Events.Picked({ points })) : moved;
            };
            const point = (at: typeof ChartInspection.Position.Type) => ($.model.pinned ? $.model : show(inspection.probe(at)).evolve({ pointer: at }));
            const leave = () => ($.model.pinned ? $.evolve({ drag: null }) : show(Option.none()).evolve({ pointer: null, drag: null }));
            const select = (drag: NonNullable<(typeof Model.Type)['drag']>) => $.evolve({ drag: null }).emit(Events.Brushed({ interval: inspection.interval(brush ?? 'x', inspection.brush(brush ?? 'x', selection, drag)) }));
            const transform = (factor: number, offset: typeof ChartInspection.Position.Type) =>
                zoom === undefined
                    ? $.model
                    : $.evolve({ zooming: true }).emit(Events.Zoomed({ interval: inspection.interval(zoom.axes, { x: [(scene.chart.x - offset.x) / factor, (scene.chart.x + scene.chart.width - offset.x) / factor], y: [(scene.chart.y + scene.chart.height - offset.y) / factor, (scene.chart.y - offset.y) / factor] }) }));
            return Message.match(message, {
                Measured: (layout) => $.evolve({ layout }),
                Changed: ({ previous: { rows, hidden } }) => {
                    const { changes, live, layout, zooming, opened } = $.model;
                    const isOpening = compile($.reads.environment)(rows)(layout)(live)(hidden).scene.points.length === 0;
                    const isInstant = zooming || Option.isSome(live);
                    const leaving = isInstant || isOpening ? Option.none() : Option.orElse($.model.leaving, () => Option.some({ rows, ...(hidden !== undefined && { hidden }) }));
                    const change = changes + (Option.isSome(leaving) && Option.isNone($.model.leaving) ? 1 : 0);
                    const next = $.evolve({ zooming: false, changes: change, opened: isOpening && !isInstant ? opened + 1 : opened, leaving });
                    return change === changes ? next : next.run(HtmlCommand.waitForAnimations(Marks, () => Message.FadedOut({ change })));
                },
                FadedOut: ({ change }) => (change === $.model.changes ? $.evolve({ leaving: Option.none() }) : $.model),
                Shown: ({ shown }) => $.evolve({ isOnScreen: shown }),
                Unavailable: () => $.evolve({ vector: true }),
                Paused: ({ paused }) => $.evolve({ paused }).emit(Events.Paused({ paused })),
                Moved: ({ event }) =>
                    Move.Event.match(event, {
                        Hovered: ({ local }) => point(local),
                        Exited: leave,
                        Started: ({ local }) => (brush === undefined ? point(local) : $.evolve({ drag: { from: local, to: local } })),
                        Moved: ({ local }) => ($.model.drag === null ? point(local) : $.evolve({ drag: { from: $.model.drag.from, to: local } })),
                        Ended: ({ local }) => ($.model.drag === null ? $.model : select({ from: $.model.drag.from, to: local })),
                        Cancelled: leave,
                    }),
                Pressed: ({ at }) => ($.model.pinned ? show(inspection.probe(at)).evolve({ pointer: at }) : show(inspection.probe(at), { pinned: true }).evolve({ pointer: null })),
                Zoomed: ({ factor, offset }) => transform(factor, offset),
                Magnified: ({ steps }) => {
                    const factor = step ** steps;
                    const { x, y } = Option.getOrElse(reading, () => ({ x: scene.chart.x + scene.chart.width / 2, y: scene.chart.y + scene.chart.height / 2 }));
                    return transform(factor, { x: x * (1 - factor), y: y * (1 - factor) });
                },
                PressedKey: ({ key, shift }) => {
                    const pan = PANS[key];
                    const share = 1 - 1 / step;
                    return shift && brush === undefined && zoom !== undefined && pan !== undefined
                        ? transform(1, { x: pan.x * scene.chart.width * share, y: pan.y * scene.chart.height * share })
                        : Option.match(inspection.step(reading, key), {
                              onNone: () => $.model,
                              onSome: (found) => {
                                  const from = $.model.drag?.from ?? Option.getOrElse(reading, () => found);
                                  return show(Option.some(found), { source: 'keyboard' }).evolve({ pointer: null, drag: shift && brush !== undefined ? { from: { x: from.x, y: from.y }, to: { x: found.x, y: found.y } } : null });
                              },
                          });
                },
                Committed: () => ($.model.drag === null ? show(reading, { source: 'keyboard', pinned: !$.model.pinned }) : select($.model.drag)),
                Cleared: () => show(Option.none()).evolve({ pointer: null, drag: null }),
                Focused: ({ visible }) => (visible && inspected === null ? show(inspection.step(reading, 'End'), { source: 'keyboard' }) : $.model),
                Unfocused: () => ($.model.source === 'pointer' || $.model.pinned ? $.model : show(Option.none()).evolve({ drag: null })),
                Toggled: ({ series }) => $.emit(Events.Toggled({ series })),
                Emphasized: ({ series }) => $.evolve({ emphasis: series }),
                ToggledTable: ({ open }) => $.evolve({ isTableOpen: open }),
                Silenced: () => $.evolve({ sounding: false }),
                Listened: () => ($.model.sounding ? $.evolve({ sounding: false }).run(Command.interrupt(ChartSound)) : $.evolve({ sounding: true }).run(Command.map(ChartSound.make({ lines: linesOf(compiledFor($)) }), () => Message.Silenced()))),
                Ticked: ({ time }) => {
                    const paused = $.props.paused ?? $.model.paused;
                    const live = Option.zipWith(liveOf($.props.data), $.model.live, (window, state) => (paused ? LiveWindow.pause(state, time) : window.advance(state, time, $.reads.environment)));
                    return ($.model.pointer === null || $.model.pinned ? $ : show(inspection.probe($.model.pointer))).evolve({ live, held: paused ? Option.some($.props.data) : Option.none() });
                },
            });
        },
        parts: (p, model) => {
            const { environment } = p.reads;
            const { brush, description, label, paused = model.paused, pending = false, selection, zoom } = p.props;
            const { definition: shape, scene, series, legend: entries, samples, raster, below, marks, above, latest: heads, inspection, leaving, reading } = compiledFor({ props: p.props, model, reads: p.reads });
            const { direction, format, locale, theme } = environment;
            const words = localize(locale);
            const { axis, stops } = inspection;
            const across = axis === 'x' ? 'y' : 'x';
            const nothing = pending ? words.loading : words.missing;
            const text = textOf(format);
            const scope = `${p.id('scene')}-`;
            const captionOf = (key: string) => nameOf(key, environment);
            const swatch =
                (key: string, color: string) =>
                <M>(h: Html.H<M>) =>
                    Drawing.swatch(h, series.slot(key) === undefined ? [] : (samples.get(key) ?? []), color, scope, theme.background).attrs(asPart('swatch'));
            const textAlong = (point: ChartPoint<D, X, Y>, along: 'x' | 'y') => {
                const presentation = shape.scales[along]?.axis;
                const ticks = presentation === false ? undefined : presentation?.ticks;
                const write: (value: ChartValue) => string = ticks === false || ticks?.format === undefined ? text : ticks.format;
                const [low, high] = along === 'y' ? [point.y1Value, point.y2Value] : [point.x1Value, point.x2Value];
                const ranged = (along === 'y' ? point.yInterval : point.xInterval) === 'range' && low !== undefined && high !== undefined && !Equal.equals(low, high);
                return ranged ? Array.dedupe([write(low), write(high)]).join(' – ') : write(point[`${along}Value`]);
            };
            const read = (found: Pick<(typeof stops)[number], 'value' | 'points'>) => {
                const heading = found.points[0] === undefined ? text(found.value) : (title?.(found.points[0], environment) ?? textAlong(found.points[0], axis));
                const rows = found.points.map((point) => {
                    const named = series.nameOf(point);
                    const rank = series.slot(named);
                    const caption = captionOf(named);
                    const color = rank === undefined ? point.color : scene.colors.map(named);
                    return { point, rank: rank ?? found.points.length, series: (point.group === null && rank === undefined) || caption === heading ? '' : caption, color, swatch: swatch(named, color), value: value?.(point, environment) ?? textAlong(point, across) };
                });
                return { value: found.value, title: heading, rows: Array.sortWith(rows, ({ rank }) => rank, Number.Order) };
            };
            const pointed = Option.map(reading, (found) => ({ ...read(found), x: found.x, y: found.y, pinned: model.pinned }));
            const announced = Option.orElse(pointed, () => Option.map(Array.last(stops), read));
            const points = Option.match(reading, { onNone: () => [], onSome: (found) => found.points });
            const focus = Array.head(points).pipe(
                Option.map((primary): ChartFocusState<D, X, Y> => ({ primary, group: points, source: model.source, pinned: model.pinned })),
                Option.getOrNull,
            );
            const names = Array.dedupe(scene.points.map((point) => series.nameOf(point)));
            const position = Option.match(reading, { onNone: () => stops.length - 1, onSome: (current) => stops.findIndex((stop) => stop[axis] === current[axis]) });

            const control = p.part('div', (b) =>
                b
                    .attrs({
                        id: p.id('control'),
                        role: 'slider',
                        tabindex: '0',
                        'aria-label': label,
                        'aria-describedby': description === undefined ? undefined : p.id('description'),
                        'aria-orientation': axis === 'x' ? 'horizontal' : 'vertical',
                        'aria-valuemin': '0',
                        'aria-valuemax': `${Math.max(0, stops.length - 1)}`,
                        'aria-valuenow': `${Math.max(0, position)}`,
                        'aria-valuetext': Option.match(announced, {
                            onNone: () => nothing,
                            onSome: ({ title: heading, rows }) =>
                                `${heading}: ${format.list(rows.length === 0 ? [nothing] : rows.map((row) => [row.series, row.value, position === stops.length - 1 ? { [-1]: words.falling, 0: '', 1: words.rising }[heads[row.point.group === null ? '' : String(row.point.group)]?.trend ?? 0] : ''].filter((part) => part !== '').join(' ')))}`,
                        }),
                        ...asPart('control'),
                    })
                    .onMount(ChartControl({ axes: brush ?? (zoom === undefined ? axis : 'xy'), zoom: zoom === undefined ? null : { ...Struct.omit(zoom, ['axes', 'step']), pan: brush === undefined } }))
                    .on('focus', ({ focusVisible }) => Message.Focused({ visible: focusVisible }))
                    .on(
                        'keydown',
                        HtmlKeyboard.shortcuts([
                            ...KEYS.flatMap((key) => [true, false].map((shift) => ({ key, shift, repeat: true, message: Message.PressedKey({ key, shift }) }))),
                            ...(zoom === undefined ? [] : Record.collect(STEPS, (key, steps) => ({ key, repeat: true, message: Message.Magnified({ steps }) }))),
                            ...['Enter', ' '].map((key) => ({ key, message: Message.Committed() })),
                            ...(Option.isNone(reading) && model.drag === null ? [] : [{ key: 'Escape', message: Message.Cleared() }]),
                        ]),
                        { preventDefault: true },
                    ),
            );
            const legend = entries.map(({ key, value: bound, color }) => ({
                key,
                color,
                swatch: swatch(key, color),
                label: series.slot(key) === undefined ? UndefinedOr.match(bound, { onUndefined: () => '', onDefined: text }) : captionOf(key),
                item: p.part('button', (b) =>
                    b
                        .attrs({ type: 'button', 'aria-pressed': `${names.includes(key)}`, ...asPart('legendItem') })
                        .on('click', Message.Toggled({ series: key }))
                        .on('pointerenter', Message.Emphasized({ series: key }))
                        .on('pointerleave', Message.Emphasized({ series: null }))
                        .on('focus', Message.Emphasized({ series: key }))
                        .on('blur', Message.Emphasized({ series: null })),
                ),
            }));
            const root = p.part('figure', (b) =>
                b.attrs({ lang: locale.toString(), dir: direction, ...asPart('root'), 'aria-busy': pending ? 'true' : undefined, 'data-pending': pending ? '' : undefined, 'data-live': Option.isSome(model.live) ? '' : undefined, 'data-empty': scene.points.length === 0 ? '' : undefined }),
            );
            const within = Number.clamp({ minimum: 0, maximum: 1 });
            const place = ({ x, y, color = 'currentcolor' }: { readonly x: number; readonly y: number; readonly color?: string }, side: 'left' | 'right') => ({
                'data-side': (side === 'left') === (direction === 'rtl') ? 'end' : 'start',
                style: `--series-color:${color};--chart-x:${within(direction === 'rtl' ? 1 - x : x)};--chart-y:${within(y)}`,
            });
            const tooltip = p.part('div', (b) => {
                const { x, y } = Option.getOrElse(pointed, () => scene.chart);
                return b.attrs({ hidden: Option.isNone(pointed) ? '' : undefined, 'aria-hidden': 'true', ...asPart('tooltip'), 'data-pinned': model.pinned ? '' : undefined, ...place({ x: x / scene.width, y: y / scene.height }, x > scene.width / 2 ? 'left' : 'right') });
            });
            const opening = openingOf(scene, across);
            const plotted = p.part('div', (b) => b.ref(Marks).attrs({ ...asPart('marks'), 'aria-hidden': 'true', ...opening }));
            const canvas = raster === null ? undefined : p.part('div', (b) => b.attrs({ ...asPart('raster'), 'aria-hidden': 'true', ...opening }).onMount(SceneRaster({ scene: raster, focus, emphasis: model.emphasis, dimmedOpacity: theme.dimmedOpacity })));
            const listen = p.part('button', (b) => b.attrs({ type: 'button', 'aria-pressed': `${model.sounding}`, ...asPart('listen', 'button') }).on('click', Message.Listened()));
            const pause = p.part('button', (b) => b.attrs({ type: 'button', ...asPart('pause', 'button') }).on('click', Message.Paused({ paused: !paused })));
            const disclosure = p.part('details', (b) => b.attrs(asPart('disclosure')).on('toggle', ({ open }) => Message.ToggledTable({ open })));
            const latest = Record.collect(heads, (heading, last) => ({ ...last, key: heading, series: captionOf(heading), text: text(last.value), color: scene.colors.map(heading), x: (scene.chart.x + scene.chart.width) / scene.width, y: (scene.scales['y']?.map(last.value) ?? 0) / scene.height }));

            const plot = <M>(h: Html.H<M>) => {
                const cursor = Option.map(reading, ({ value: at }) => ({ axes: axis, state: { anchor: 'value' as const, value: axis === 'x' ? { x: at } : { y: at }, source: model.source, pinned: model.pinned } }));
                const { under, over } = resolveFocusPresentation(scene, focus, null, focus === null ? Option.getOrNull(cursor) : null);
                const focused = focus === null ? marks : resolveMarkStateScene({ ...scene, nodes: marks }, focus).scene.nodes;
                const lit = new Set(points.map(({ key }) => key));
                const isRaised = (focused !== marks || model.emphasis !== null) && Option.isNone(model.leaving);
                const after = isRaised
                    ? SceneSeries.raise(
                          focused,
                          (unit) =>
                              series.ofNode(unit) === model.emphasis ||
                              SceneSeries.leavesOf([unit])
                                  .flatMap(SceneSeries.ownersOf)
                                  .some(({ key }) => lit.has(key)),
                      )
                    : focused;
                const before = Option.match(leaving, { onNone: () => [], onSome: (old) => old.marks });
                const band = selection === undefined && model.drag === null ? undefined : inspection.brush(brush ?? 'x', selection ?? {}, model.drag);
                const picture = h.svg.attrs({ viewBox: `0 0 ${scene.width} ${scene.height}`, 'aria-hidden': 'true', direction });
                return h.div.attrs({ dir: direction, ...asPart('plot'), style: `--chart-ratio:${scene.width}/${scene.height}` }).children(
                    canvas?.(h.div.key(`canvas-${model.opened}`)),
                    picture.key('under').children(Drawing.definitions(h, scene, series, theme, scope), Drawing.layer(h, below, scope, series, theme.background), Drawing.layer(h, under, scope, series, theme.background)),
                    plotted(h.div.key(`marks-${model.opened}`)).children(...Drawing.marks(h, { before, after: series.dim(after, model.emphasis, theme.dimmedOpacity), turn: model.changes, most: environment.markBudget / MOVING }, scene, scope, series, theme.background)),
                    picture.key('over').children(
                        ...Option.toArray(reading)
                            .filter(() => recede)
                            .map((found) => h.rect.key('later').attrs({ ...Record.map(inspection.after(found), String), ...asPart('later'), fill: theme.background })),
                        Drawing.layer(h, above, scope, series, theme.background),
                        Drawing.layer(h, over, scope, series, theme.background),
                        band !== undefined && h.rect.attrs({ ...asPart('selection'), x: `${band.x[0]}`, y: `${band.y[0]}`, width: `${band.x[1] - band.x[0]}`, height: `${band.y[1] - band.y[0]}` }),
                    ),
                    control(h.div),
                );
            };
            const table = <M>(h: Html.H<M>) =>
                disclosure(h.details).children(
                    h.summary(words.table),
                    model.isTableOpen &&
                        h.table.attrs(asPart('table')).children(
                            h.caption(label),
                            h.thead.children(h.tr.children(h.td, ...names.map((heading) => h.th.attr('scope', 'col').children(captionOf(heading))))),
                            h.tbody.children(
                                ...stops.map((stop) => {
                                    const { title: heading, rows } = read(stop);
                                    const values = new Map(rows.map((row) => [series.nameOf(row.point), row.value]));
                                    return h.tr.key(stop.points[0]?.key ?? String(stop.value)).children(h.th.attr('scope', 'row').children(heading), ...names.map((column) => h.td(values.get(column) ?? words.missing)));
                                }),
                            ),
                        ),
                );
            const figure = <M>(h: Html.H<M>) =>
                root(h.figure).children(
                    h.figcaption.children(label, description !== undefined && h.p.id(p.id('description')).children(description)),
                    legend.length > 1 &&
                        h.ul
                            .attrs({ ...asPart('legend'), 'aria-label': words.series })
                            .children(...legend.map(({ key, label: entry, swatch: picture, item }) => h.li.key(key).children((scene.colors.kind ?? 'categorical') === 'categorical' ? item(h.button).children(picture(h), entry) : h.span.children(picture(h), entry)))),
                    plot(h).children(
                        ...latest.map((edge) =>
                            h.span
                                .key(edge.key)
                                .attrs({ 'aria-hidden': 'true', ...asPart('latest'), 'data-trend': edge.trend === undefined ? undefined : `${edge.trend}`, ...place(edge, 'right') })
                                .children(edge.text),
                        ),
                        tooltip(h.div).children(...Option.match(pointed, { onNone: () => [], onSome: ({ title: heading, rows }) => [h.strong(heading), rows.length === 0 ? h.p(nothing) : h.dl.children(...rows.map((row) => h.div.key(row.point.key).children(row.swatch(h), h.dt(row.series), h.dd(row.value))))] })),
                        scene.points.length === 0 && h.p.attrs(asPart('empty')).children(nothing),
                    ),
                    stops.length > 1 && scene.scales[across]?.invert !== undefined && listen(h.button).children(words.listen),
                    Option.isSome(model.live) && pause(h.button).children(paused ? words.resume : words.pause),
                    table(h),
                );
            return { scene, reading: pointed, legend, latest, root, plot, tooltip, listen, pause, table, figure };
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { chart };
