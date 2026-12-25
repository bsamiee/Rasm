import { translate } from '@rasm/intl/translate';
import { Move } from '@rasm/web-interaction/pointer/move';
import type { ChartDefinition, ChartFocusState, ChartPoint, ChartScene, ChartValue } from '@tanstack/charts/types';
import { resolveFocusPresentation } from '@tanstack/charts/universal';
import { Array, DateTime, Effect, Equal, Function, Number, Option, Predicate, Queue, Record, Schema, SchemaGetter, Stream, Struct } from 'effect';
import { Command, Renderer, Subscription, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlKeyboard, HtmlSubscription } from 'effect/ui/html';
import { ChartControl } from '#/control';
import { ChartInspection } from '#/inspection';
import { legendOf } from '#/legend';
import { LiveWindow } from '#/live-window';
import { ChartProvider } from '#/provider';
import { compileScene } from '#/scene/compile';
import { Drawing } from '#/scene/draw';
import { measureText } from '#/scene/measure';
import { SceneRaster } from '#/scene/raster';
import type { SceneSeries } from '#/scene/series';
import { showStates } from '#/scene/states';
import { textOf } from '#/scene/text';
import { ChartSound } from '#/sound';

// --- [VALUES] --------------------------------------------------------------------------

const KEYS = ['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown', 'Home', 'End'] as const;

const PANS: Record.ReadonlyRecord<string, { readonly x: number; readonly y: number }> = { ArrowLeft: { x: 1, y: 0 }, ArrowRight: { x: -1, y: 0 }, ArrowUp: { x: 0, y: 1 }, ArrowDown: { x: 0, y: -1 } };

const STRIDE = 0.1;

const STILL: ReturnType<LiveWindow<never>['frame']> = { x: [DateTime.toDateUtc(DateTime.makeUnsafe(0)), DateTime.toDateUtc(DateTime.makeUnsafe(0))], y: [0, 0], rows: [], latest: {}, extensions: new Set() };

const FACTORS = { '+': 1.25, '=': 1.25, '-': 0.8 } as const;

const Leaving = Renderer.ref<SVGGElement>('ChartLeaving');

const Rest = Command.make('ChartRest', {}, () => Effect.sleep('250 millis'));

const texts = translate(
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
    brush: Schema.optionalKey(ChartInspection.Axes),
    zoom: Schema.optionalKey(Schema.Struct({ axes: ChartInspection.Axes, wheelSpeed: Schema.optionalKey(Schema.Finite) })),
    paused: Schema.optionalKey(Schema.Boolean),
    pending: Schema.optionalKey(Schema.Boolean),
};

const State = Schema.Struct({
    layout: Layout,
    changes: Schema.Int,
    fades: Schema.Int,
    opened: Schema.Int,
    rests: Schema.Boolean,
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
    shown: Schema.Boolean,
    tabled: Schema.Boolean,
});

const messages = {
    ...ChartControl.messages,
    ...SceneRaster.messages,
    Paused: { paused: Schema.Boolean },
    Keyed: { key: Schema.Literals(KEYS), shift: Schema.Boolean },
    Magnified: { factor: Schema.Finite },
    Committed: {},
    Cleared: {},
    Listened: {},
    Silenced: {},
    Focused: { visible: Schema.Boolean },
    Toggled: { series: Schema.String },
    Emphasized: { series: Schema.NullOr(Schema.String) },
    Tabled: { open: Schema.Boolean },
    Ticked: { time: Schema.Finite },
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const asPart = (part: string): Readonly<Record<string, string>> => ({ part: `${part} Chart-${part}` });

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
}: {
    readonly name: string;
    readonly data: Schema.Codec<Data, unknown>;
    readonly definition: (data: Data, environment: Environment, frame: [Row] extends [never] ? object : ReturnType<LiveWindow<Row>['frame']>) => ChartDefinition<D, X, Y>;
    readonly feed?: (data: Data) => ConstructorParameters<typeof LiveWindow<Row>>[0];
    readonly recede?: boolean;
    readonly title?: (point: ChartPoint<D, X, Y>, environment: Environment) => string;
    readonly value?: (point: ChartPoint<D, X, Y>, environment: Environment) => string;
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
    const Model = Schema.Struct({ ...State.fields, leaving: Schema.Option(data), held: Schema.Option(data) });
    const Message = UiSchema.TaggedEnum({ ...messages, Changed: { previous: data }, Rested: { change: Schema.Int }, Left: { change: Schema.Int } });

    const liveOf = Function.memoize((rows: Data) => Option.map(Option.fromUndefinedOr(feed), (rowsOf) => new LiveWindow(rowsOf(rows))));

    const compile = Function.memoize((environment: Environment) =>
        Function.memoize((rows: Data) =>
            Function.memoize(({ width, height, font }: typeof Layout.Type) => {
                const layout = { width, height, ...(font !== undefined && { measureText: measureText(font) }) };
                return Function.memoize((live: Option.Option<typeof LiveWindow.State.Type>) => {
                    const frame = Option.getOrElse(
                        Option.zipWith(liveOf(rows), live, (window, state) => window.frame(state, environment.transition)),
                        () => STILL,
                    );
                    const compiled = compileScene(definition(rows, environment, frame), layout, environment);
                    return { ...compiled, latest: frame.latest, inspection: new ChartInspection(compiled.scene, compiled.definition, { extensions: frame.extensions, positions: compiled.positions }) };
                });
            }),
        ),
    );
    const unbounded = Function.memoize((environment: Environment) => ({ ...environment, markBudget: Number.Number.POSITIVE_INFINITY }));
    const drawn = ({ props, model, reads }: { readonly props: typeof Props.Type; readonly model: typeof Model.Type; readonly reads: { readonly environment: Environment } }) => {
        const compiled = compile(model.vector ? unbounded(reads.environment) : reads.environment)(Option.getOrElse(model.held, () => props.data))(model.layout)(model.live);
        const target = props.inspected === undefined ? model.inspected : props.inspected;
        return { ...compiled, target, reading: Option.flatMap(Option.fromNullOr(target), (at) => compiled.inspection.locate(at)) };
    };

    return Html.component({ name, props: Props, model: Model, message: Message, events: Events, reads: { environment: { provider: ChartProvider } } }).make({
        onPropsChange: ({ data: rows }, { data: previous }) => (rows === previous ? undefined : Message.Changed({ previous })),
        init: ({ props }) =>
            ({
                layout: props.size ?? { width: 640, height: 320 },
                changes: 0,
                fades: 0,
                opened: 0,
                rests: true,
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
                shown: true,
                tabled: false,
            }) as const,
        subscriptions: ({ model: { live, layout, paused, shown }, props }) =>
            live.pipe(
                Option.filter(({ pace }) => shown && !(pace === 'resting' && (props.paused ?? paused))),
                Option.map(({ pace, span }) => Subscription.make('ChartFrames', (props.paused ?? paused) ? 0 : { moving: 0, resting: 0, scrolling: Math.exp(span.to) / layout.width / devicePixelRatio, stepping: 1000 }[pace], (interval) => frames(interval).pipe(Stream.map((time) => Message.Ticked({ time }))))),
                Option.toArray,
            ),
        update: ($, message) => {
            const { scene, inspection, target: held, reading } = drawn($);
            const { brush, selection = {}, zoom } = $.props;
            const show = (next: typeof reading, { source = 'pointer', pinned = false }: Partial<Pick<typeof Model.Type, 'source' | 'pinned'>> = {}) => {
                const points = Option.match(next, { onNone: () => [], onSome: (found) => found.points });
                const target = Option.match(next, { onNone: () => null, onSome: (found) => ({ value: found.value, ...Record.getSomes({ key: Option.map(Array.head(points), ({ key }) => key) }) }) });
                const shown = Equal.equals(target, held) ? $.evolve({ pinned, source }) : $.evolve({ inspected: target, pinned, source }).emit(Events.Inspected({ value: target?.value ?? null, points }));
                return pinned ? shown.emit(Events.Picked({ points })) : shown;
            };
            const point = (at: typeof ChartInspection.Position.Type) => ($.model.pinned ? $.model : show(inspection.probe(at)).evolve({ pointer: at }));
            const leave = () => ($.model.pinned ? $.evolve({ drag: null }) : show(Option.none()).evolve({ pointer: null, drag: null }));
            const select = (drag: NonNullable<(typeof Model.Type)['drag']>) => $.evolve({ drag: null }).emit(Events.Brushed({ interval: inspection.interval(brush ?? 'x', inspection.brush(brush ?? 'x', selection, drag)) }));
            const transform = (factor: number, offset: typeof ChartInspection.Position.Type) =>
                zoom === undefined
                    ? $.model
                    : $.evolve({ rests: false }).emit(Events.Zoomed({ interval: inspection.interval(zoom.axes, { x: [(scene.chart.x - offset.x) / factor, (scene.chart.x + scene.chart.width - offset.x) / factor], y: [(scene.chart.y + scene.chart.height - offset.y) / factor, (scene.chart.y - offset.y) / factor] }) }));
            return Message.match(message, {
                Measured: (layout) => $.evolve({ layout }),
                Changed: ({ previous }) => {
                    const change = $.model.changes + 1;
                    const fades = $.model.fades + ($.model.rests && Option.isNone($.model.live) ? 1 : 0);
                    const wasEmpty = compile($.reads.environment)(previous)($.model.layout)($.model.live).scene.points.length === 0;
                    return $.evolve({ changes: change, rests: false, fades, opened: wasEmpty ? fades : $.model.opened, leaving: wasEmpty || fades === $.model.fades ? Option.none() : Option.some(previous) }).run(Command.map(Rest.make(), () => Message.Rested({ change })));
                },
                Rested: ({ change }) => (change === $.model.changes ? $.run(Command.map(HtmlCommand.WaitForAnimations.make({ ref: Leaving }), () => Message.Left({ change }))) : $.model),
                Left: ({ change }) => (change === $.model.changes ? $.evolve({ rests: true, leaving: Option.none() }) : $.model),
                Shown: ({ shown }) => $.evolve({ shown }),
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
                Magnified: ({ factor }) => {
                    const { x, y } = Option.getOrElse(reading, () => ({ x: scene.chart.x + scene.chart.width / 2, y: scene.chart.y + scene.chart.height / 2 }));
                    return transform(factor, { x: x * (1 - factor), y: y * (1 - factor) });
                },
                Keyed: ({ key, shift }) => {
                    const stride = PANS[key];
                    return shift && brush === undefined && zoom !== undefined && stride !== undefined
                        ? transform(1, { x: stride.x * scene.chart.width * STRIDE, y: stride.y * scene.chart.height * STRIDE })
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
                Focused: ({ visible }) => (visible && held === null ? show(inspection.step(reading, 'End'), { source: 'keyboard' }) : $.model),
                Unfocused: () => ($.model.source === 'pointer' || $.model.pinned ? $.model : show(Option.none()).evolve({ drag: null })),
                Toggled: ({ series }) => $.emit(Events.Toggled({ series })),
                Emphasized: ({ series }) => $.evolve({ emphasis: series }),
                Tabled: ({ open }) => $.evolve({ tabled: open }),
                Silenced: () => $.evolve({ sounding: false }),
                Listened: () => ($.model.sounding ? $.evolve({ sounding: false }).run(Command.interrupt(ChartSound)) : $.evolve({ sounding: true }).run(Command.map(ChartSound.make({ lines: linesOf(drawn($)) }), () => Message.Silenced()))),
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
            const { definition: shape, scene, series, raster, below, marks, above, latest: heads, inspection, reading } = drawn({ props: p.props, model, reads: p.reads });
            const { direction, format, locale, theme } = environment;
            const words = texts(locale);
            const { axis, stops } = inspection;
            const across = axis === 'x' ? 'y' : 'x';
            const nothing = pending ? words.loading : words.missing;
            const text = textOf(format);
            const textAlong = (point: ChartPoint<D, X, Y>, along: 'x' | 'y') => {
                const presentation = shape.scales[along]?.axis;
                const ticks = presentation === false ? undefined : presentation?.ticks;
                const spoken: (value: ChartValue) => string = ticks === false || ticks?.format === undefined ? text : ticks.format;
                const [low, high] = along === 'y' ? [point.y1Value, point.y2Value] : [point.x1Value, point.x2Value];
                const ranged = (along === 'y' ? point.yInterval : point.xInterval) === 'range' && low !== undefined && high !== undefined && !Equal.equals(low, high);
                return ranged ? Array.dedupe([spoken(low), spoken(high)]).join(' – ') : spoken(point[`${along}Value`]);
            };
            const read = (found: Pick<(typeof stops)[number], 'value' | 'points'>) => {
                const heading = found.points[0] === undefined ? text(found.value) : (title?.(found.points[0], environment) ?? textAlong(found.points[0], axis));
                const rows = found.points.map((point) => {
                    const named = series.nameOf(point);
                    const slot = series.slot(named);
                    return { point, slot: slot ?? found.points.length, series: (point.group === null && slot === undefined) || named === heading ? '' : named, color: slot === undefined ? point.color : scene.colors.map(named), value: value?.(point, environment) ?? textAlong(point, across) };
                });
                return { value: found.value, title: heading, rows: Array.sortWith(rows, ({ slot }) => slot, Number.Order) };
            };
            const shown = Option.map(reading, (found) => ({ ...read(found), x: found.x, y: found.y, pinned: model.pinned }));
            const spoken = Option.orElse(shown, () => Option.map(Array.last(stops), read));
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
                        'aria-valuetext': Option.match(spoken, {
                            onNone: () => nothing,
                            onSome: ({ title: heading, rows }) =>
                                `${heading}: ${format.list(rows.length === 0 ? [nothing] : rows.map((row) => [row.series, row.value, position === stops.length - 1 ? { [-1]: words.falling, 0: '', 1: words.rising }[heads[row.point.group === null ? '' : String(row.point.group)]?.trend ?? 0] : ''].filter((part) => part !== '').join(' ')))}`,
                        }),
                        ...asPart('control'),
                    })
                    .onMount(ChartControl({ axes: brush ?? (zoom === undefined ? axis : 'xy'), zoom: zoom === undefined ? null : { ...Struct.omit(zoom, ['axes']), pan: brush === undefined } }))
                    .on('focus', ({ focusVisible }) => Message.Focused({ visible: focusVisible }))
                    .on(
                        'keydown',
                        HtmlKeyboard.shortcuts([
                            ...KEYS.flatMap((key) => [true, false].map((shift) => ({ key, shift, repeat: true, message: Message.Keyed({ key, shift }) }))),
                            ...(zoom === undefined ? [] : Record.collect(FACTORS, (key, factor) => ({ key, repeat: true, message: Message.Magnified({ factor }) }))),
                            ...['Enter', ' '].map((key) => ({ key, message: Message.Committed() })),
                            ...(Option.isNone(reading) && model.drag === null ? [] : [{ key: 'Escape', message: Message.Cleared() }]),
                        ]),
                        { preventDefault: true },
                    ),
            );
            const legend = legendOf(scene.colors).map(({ key, value: bound, color }) => ({
                key,
                color,
                label: bound === undefined ? '' : text(bound),
                item: p.part('button', (b) =>
                    b
                        .attrs({ type: 'button', 'aria-pressed': `${names.includes(key)}`, ...asPart('legendItem'), style: `--series-color:${color}` })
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
            const place = ({ x, y, color = 'currentcolor' }: { readonly x: number; readonly y: number; readonly color?: string }, side: 'left' | 'right') => ({
                'data-side': (side === 'left') === (direction === 'rtl') ? 'end' : 'start',
                style: `--series-color:${color};--chart-x:${direction === 'rtl' ? 1 - x : x};--chart-y:${y}`,
            });
            const tooltip = p.part('div', (b) => {
                const { x, y } = Option.getOrElse(shown, () => scene.chart);
                return b.attrs({ hidden: Option.isNone(shown) ? '' : undefined, 'aria-hidden': 'true', ...asPart('tooltip'), 'data-pinned': model.pinned ? '' : undefined, ...place({ x: x / scene.width, y: y / scene.height }, x > scene.width / 2 ? 'left' : 'right') });
            });
            const leaving = p.part('g', (b) => b.ref(Leaving).attrs({ ...asPart('marks'), 'data-ending-style': '' }));
            const opens = model.fades === model.opened ? openingOf(scene, across) : {};
            const canvas = raster === null ? undefined : p.part('div', (b) => b.attrs({ ...asPart('raster'), 'aria-hidden': 'true', ...opens }).onMount(SceneRaster({ scene: raster, focus, emphasis: model.emphasis, dimmedOpacity: theme.dimmedOpacity })));
            const listen = p.part('button', (b) => b.attrs({ type: 'button', 'aria-pressed': `${model.sounding}`, ...asPart('listen') }).on('click', Message.Listened()));
            const pause = p.part('button', (b) => b.attrs({ type: 'button', ...asPart('pause') }).on('click', Message.Paused({ paused: !paused })));
            const disclosure = p.part('details', (b) => b.attrs(asPart('disclosure')).on('toggle', ({ open }) => Message.Tabled({ open })));
            const latest = Record.collect(heads, (heading, held) => ({ ...held, series: heading, text: text(held.value), color: scene.colors.map(heading), x: (scene.chart.x + scene.chart.width) / scene.width, y: (scene.scales['y']?.map(held.value) ?? 0) / scene.height }));

            const plot = <M>(h: Html.H<M>) => {
                const cursor = Option.map(reading, ({ value: at }) => ({ axes: axis, state: { anchor: 'value' as const, value: axis === 'x' ? { x: at } : { y: at }, source: model.source, pinned: model.pinned } }));
                const { under, over } = resolveFocusPresentation(scene, focus, null, focus === null ? Option.getOrNull(cursor) : null);
                const scope = `${p.id('scene')}-`;
                const shownMarks = series.dim(focus === null ? marks : showStates(marks, focus), model.emphasis, theme.dimmedOpacity);
                const replaced = Option.map(model.leaving, (rows) => compile(environment)(rows)(model.layout)(model.live));
                const band = selection === undefined && model.drag === null ? undefined : inspection.brush(brush ?? 'x', selection ?? {}, model.drag);
                return h.div.attrs({ dir: direction, ...asPart('plot'), style: `--chart-ratio:${scene.width}/${scene.height}` }).children(
                    canvas?.(h.div),
                    h.svg.attrs({ viewBox: `0 0 ${scene.width} ${scene.height}`, 'aria-hidden': 'true', direction }).children(
                        Drawing.definitions(h, scene, theme, scope),
                        Drawing.layer(h, below, scope, series),
                        Drawing.layer(h, under, scope, series),
                        h.g.children(
                            ...Option.toArray(replaced).map((old) =>
                                leaving(h.g)
                                    .key(`${model.fades - 1}`)
                                    .children(Drawing.layer(h, old.marks, scope, old.series)),
                            ),
                            h.g
                                .key(`${model.fades}`)
                                .attrs({ ...asPart('marks'), 'data-entering': Option.isSome(replaced) ? '' : undefined, ...opens })
                                .children(Drawing.layer(h, shownMarks, scope, series)),
                        ),
                        ...Option.toArray(reading)
                            .filter(() => recede)
                            .map((found) => h.rect.key('later').attrs({ ...Record.map(inspection.after(found), String), ...asPart('later'), fill: theme.background })),
                        Drawing.layer(h, above, scope, series),
                        Drawing.layer(h, over, scope, series),
                        band !== undefined && h.rect.attrs({ ...asPart('selection'), x: `${band.x[0]}`, y: `${band.y[0]}`, width: `${band.x[1] - band.x[0]}`, height: `${band.y[1] - band.y[0]}` }),
                    ),
                    control(h.div),
                );
            };
            const table = <M>(h: Html.H<M>) =>
                disclosure(h.details).children(
                    h.summary(words.table),
                    model.tabled &&
                        h.table.attrs(asPart('table')).children(
                            h.caption(label),
                            h.thead.children(h.tr.children(h.td, ...names.map((heading) => h.th.attr('scope', 'col').children(heading)))),
                            h.tbody.children(
                                ...stops.map((stop) => {
                                    const { title: heading, rows } = read(stop);
                                    const held = new Map(rows.map((row) => [series.nameOf(row.point), row.value]));
                                    return h.tr.key(stop.points[0]?.key ?? String(stop.value)).children(h.th.attr('scope', 'row').children(heading), ...names.map((column) => h.td(held.get(column) ?? words.missing)));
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
                            .children(...legend.map(({ key, label: entry, color, item }) => h.li.key(key).children((scene.colors.kind ?? 'categorical') === 'categorical' ? item(h.button).children(entry) : h.span.attr('style', `--series-color:${color}`).children(entry)))),
                    plot(h).children(
                        ...latest.map((edge) =>
                            h.span
                                .key(edge.series)
                                .attrs({ 'aria-hidden': 'true', ...asPart('latest'), 'data-trend': edge.trend === undefined ? undefined : `${edge.trend}`, ...place(edge, 'right') })
                                .children(edge.text),
                        ),
                        tooltip(h.div).children(
                            ...Option.match(shown, { onNone: () => [], onSome: ({ title: heading, rows }) => [h.strong(heading), rows.length === 0 ? h.p(nothing) : h.dl.children(...rows.map((row) => h.div.key(row.point.key).attr('style', `--series-color:${row.color}`).children(h.dt(row.series), h.dd(row.value))))] }),
                        ),
                        scene.points.length === 0 && h.p.attrs(asPart('empty')).children(nothing),
                    ),
                    stops.length > 1 && scene.scales[across]?.invert !== undefined && listen(h.button).children(words.listen),
                    Option.isSome(model.live) && pause(h.button).children(paused ? words.resume : words.pause),
                    table(h),
                );
            return { scene, reading: shown, legend, latest, root, plot, tooltip, listen, pause, table, figure };
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { chart };
