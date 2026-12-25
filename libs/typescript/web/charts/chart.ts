import { translate } from '@rasm/format/translate';
import { Move } from '@rasm/web-interaction/pointer/move';
import type { ChartDefinition, ChartFocusState, ChartPoint, ChartValue } from '@tanstack/charts/types';
import { resolveFocusPresentation } from '@tanstack/charts/universal';
import { Array, Effect, Equal, Function, Number, Option, Predicate, Queue, Record, Schema, SchemaGetter, Stream, Struct } from 'effect';
import { Command, Renderer, Subscription, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlKeyboard, HtmlSubscription } from 'effect/ui/html';
import { ChartContext } from '#/context';
import { ChartInspection } from '#/inspection';
import { legendOf } from '#/legend';
import { LiveWindow } from '#/live-window';
import { ar } from '#/locales/ar';
import { en } from '#/locales/en';
import { fa } from '#/locales/fa';
import { compileScene } from '#/scene/compile';
import { Drawing } from '#/scene/draw';
import { measureText } from '#/scene/measure';
import { Raster } from '#/scene/raster';
import { showStates } from '#/scene/states';
import { textOf } from '#/scene/text';
import { Surface } from '#/surface';
import type { Track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const KEYS = ['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown', 'Home', 'End'] as const;

const PANS: Record.ReadonlyRecord<string, { readonly x: number; readonly y: number }> = { ArrowLeft: { x: 1, y: 0 }, ArrowRight: { x: -1, y: 0 }, ArrowUp: { x: 0, y: 1 }, ArrowDown: { x: 0, y: -1 } };

const STRIDE = 0.1;

const FACTORS = { '+': 1.25, '=': 1.25, '-': 0.8 } as const;

const Leaving = Renderer.ref<SVGGElement>('ChartLeaving');

const Rest = Command.make('ChartRest', {}, () => Effect.sleep('250 millis'));

const texts = translate('en', en, { ar, fa });

// --- [TYPES] ---------------------------------------------------------------------------

type Environment = (typeof ChartContext.Environment)['Type'];

const Size = Schema.Struct({ width: Schema.Finite, height: Schema.Finite });

const Layout = Schema.Struct({ ...Size.fields, font: Schema.optionalKey(Schema.String) });

const Options = {
    label: Schema.String,
    description: Schema.optionalKey(Schema.String),
    size: Schema.optionalKey(Size),
    inspected: ChartInspection.Target.pipe(Schema.NullOr, Schema.optionalKey),
    selection: Schema.optionalKey(ChartInspection.Interval),
    brush: Schema.optionalKey(ChartInspection.Axes),
    zoom: Schema.optionalKey(Schema.Struct({ axes: ChartInspection.Axes, wheel: Schema.optionalKey(Schema.Finite) })),
    paused: Schema.optionalKey(Schema.Boolean),
};

const State = Schema.Struct({
    layout: Layout,
    changes: Schema.Int,
    fades: Schema.Int,
    rests: Schema.Boolean,
    pointer: Schema.NullOr(ChartInspection.Position),
    inspected: Schema.NullOr(ChartInspection.Target),
    source: Schema.Literals(['pointer', 'keyboard']),
    pinned: Schema.Boolean,
    emphasis: Schema.NullOr(Schema.String),
    drag: Schema.NullOr(Schema.Struct({ from: ChartInspection.Position, to: ChartInspection.Position })),
    live: Schema.Option(LiveWindow.State),
    shown: Schema.Boolean,
    tabled: Schema.Boolean,
});

const messages = {
    ...Surface.messages,
    Keyed: { key: Schema.Literals(KEYS), shift: Schema.Boolean },
    Magnified: { factor: Schema.Finite },
    Committed: {},
    Cleared: {},
    Focused: { visible: Schema.Boolean },
    Toggled: { series: Schema.String },
    Emphasized: { series: Schema.NullOr(Schema.String) },
    Tabled: { open: Schema.Boolean },
    Ticked: { time: Schema.Finite },
} as const;

interface Grammar<Data, D, X extends ChartValue, Y extends ChartValue, Frame> {
    readonly name: string;
    readonly data: Schema.Codec<Data, unknown>;
    readonly definition: (data: Data, environment: Environment, frame: Frame) => ChartDefinition<D, X, Y>;
    readonly title?: (point: ChartPoint<D, X, Y>, environment: Environment) => string;
    readonly value?: (point: ChartPoint<D, X, Y>, environment: Environment) => string;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

const make = <Data extends object, D, X extends ChartValue, Y extends ChartValue, Frame>(
    { name, data, definition, title, value }: Grammar<Data, D, X, Y, Frame>,
    timeline: {
        readonly start: (data: Data) => Option.Option<typeof LiveWindow.State.Type>;
        readonly advance: (state: typeof LiveWindow.State.Type, data: Data, time: number, environment: Environment) => typeof LiveWindow.State.Type;
        readonly frame: (state: Option.Option<typeof LiveWindow.State.Type>, data: Data, environment: Environment) => { readonly frame: Frame; readonly latest: Record.ReadonlyRecord<string, { readonly value: number; readonly trend: number }>; readonly extensions: ReadonlySet<unknown> };
    },
) => {
    const Point = Schema.declare((input): input is ChartPoint<D, X, Y> => Predicate.hasProperty(input, 'datumIndex'));
    const Events = UiSchema.TaggedEnum({ Inspected: { value: Schema.NullOr(ChartInspection.Value), points: Schema.Array(Point) }, Selected: { points: Schema.Array(Point) }, Toggled: { series: Schema.String }, Brushed: { interval: ChartInspection.Interval }, Zoomed: { interval: ChartInspection.Interval } });
    const Props = Schema.Struct({ data: data.pipe(Schema.encodeTo(Schema.Null, { decode: SchemaGetter.forbidden(() => 'rows come from the page'), encode: SchemaGetter.succeed(null) })), ...Options });
    const Model = Schema.Struct({ ...State.fields, leaving: Schema.Option(data) });
    const Message = UiSchema.TaggedEnum({ ...messages, Changed: { previous: data }, Rested: { change: Schema.Int }, Left: { change: Schema.Int } });

    const compile = Function.memoize((environment: Environment) =>
        Function.memoize((rows: Data) =>
            Function.memoize(({ width, height, font }: typeof Layout.Type) => {
                const layout = { width, height, ...(font !== undefined && { measureText: measureText(font) }) };
                return Function.memoize((live: Option.Option<typeof LiveWindow.State.Type>) => {
                    const { frame, latest, extensions } = timeline.frame(live, rows, environment);
                    const compiled = compileScene(definition(rows, environment, frame), layout, environment);
                    return { ...compiled, latest, inspection: new ChartInspection(compiled.scene, compiled.definition, extensions) };
                });
            }),
        ),
    );
    const drawn = ({ props, model, reads }: { readonly props: typeof Props.Type; readonly model: typeof Model.Type; readonly reads: { readonly environment: Environment } }) => {
        const compiled = compile(reads.environment)(props.data)(model.layout)(model.live);
        const target = props.inspected === undefined ? model.inspected : props.inspected;
        return { ...compiled, target, reading: Option.flatMap(Option.fromNullOr(target), (at) => compiled.inspection.locate(at)) };
    };

    return Html.component({ name, props: Props, model: Model, message: Message, events: Events, reads: { environment: { provider: ChartContext } } }).make({
        onPropsChange: ({ data: rows }, { data: previous }) => (rows === previous ? undefined : Message.Changed({ previous })),
        init: ({ props }) => ({ layout: props.size ?? { width: 640, height: 320 }, changes: 0, fades: 0, rests: true, leaving: Option.none(), pointer: null, inspected: null, source: 'pointer', pinned: false, emphasis: null, drag: null, live: timeline.start(props.data), shown: true, tabled: false }) as const,
        subscriptions: ({ model: { live, layout, shown }, props }) =>
            shown && props.paused !== true
                ? live.pipe(
                      Option.map(({ pace, span }) => Subscription.make('ChartFrames', { moving: 0, scrolling: Math.exp(span.to) / layout.width / devicePixelRatio, stepping: 1000 }[pace], (interval) => frames(interval).pipe(Stream.map((time) => Message.Ticked({ time }))))),
                      Option.toArray,
                  )
                : [],
        update: ($, message) => {
            const { scene, inspection, target: held, reading } = drawn($);
            const { brush, selection = {}, zoom } = $.props;
            const { chart } = scene;
            const primary = Option.flatMap(reading, ({ points }) => Array.head(points));
            const show = (next: typeof reading, { source = 'pointer', pinned = false }: Partial<Pick<typeof Model.Type, 'source' | 'pinned'>> = {}) => {
                const points = Option.match(next, { onNone: () => [], onSome: (found) => found.points });
                const target = Option.match(next, { onNone: () => null, onSome: (found) => ({ value: found.value, ...Record.getSomes({ key: Option.map(Array.head(points), ({ key }) => key) }) }) });
                const shown = Equal.equals(target, held) ? $.evolve({ pinned, source }) : $.evolve({ inspected: target, pinned, source }).emit(Events.Inspected({ value: target?.value ?? null, points }));
                return pinned ? shown.emit(Events.Selected({ points })) : shown;
            };
            const point = (at: typeof ChartInspection.Position.Type) => ($.model.pinned ? $.model : show(inspection.at(at)).evolve({ pointer: at }));
            const leave = () => ($.model.pinned ? $.evolve({ drag: null }) : show(Option.none()).evolve({ pointer: null, drag: null }));
            const select = (drag: NonNullable<(typeof Model.Type)['drag']>) => $.evolve({ drag: null }).emit(Events.Brushed({ interval: inspection.interval(brush ?? 'x', inspection.brush(brush ?? 'x', selection, drag)) }));
            const transform = (factor: number, offset: typeof ChartInspection.Position.Type) =>
                zoom === undefined ? $.model : $.evolve({ rests: false }).emit(Events.Zoomed({ interval: inspection.interval(zoom.axes, { x: [(chart.x - offset.x) / factor, (chart.x + chart.width - offset.x) / factor], y: [(chart.y + chart.height - offset.y) / factor, (chart.y - offset.y) / factor] }) }));
            return Message.match(message, {
                Measured: (layout) => $.evolve({ layout }),
                Changed: ({ previous }) => {
                    const change = $.model.changes + 1;
                    const fades = $.model.rests && Option.isNone($.model.live);
                    return $.evolve({ changes: change, rests: false, fades: $.model.fades + (fades ? 1 : 0), leaving: fades ? Option.some(previous) : Option.none() }).run(Command.map(Rest.make(), () => Message.Rested({ change })));
                },
                Rested: ({ change }) => (change === $.model.changes ? $.run(Command.map(HtmlCommand.WaitForAnimations.make({ ref: Leaving }), () => Message.Left({ change }))) : $.model),
                Left: ({ change }) => (change === $.model.changes ? $.evolve({ rests: true, leaving: Option.none() }) : $.model),
                Shown: ({ shown }) => $.evolve({ shown }),
                Moved: ({ event }) =>
                    Move.Event.match(event, {
                        Hovered: ({ local }) => point(local),
                        Left: leave,
                        Started: ({ local }) => (brush === undefined ? point(local) : $.evolve({ drag: { from: local, to: local } })),
                        Moved: ({ local }) => ($.model.drag === null ? point(local) : $.evolve({ drag: { from: $.model.drag.from, to: local } })),
                        Ended: ({ local }) => ($.model.drag === null ? $.model : select({ from: $.model.drag.from, to: local })),
                        Cancelled: leave,
                    }),
                Pressed: ({ at }) => ($.model.pinned ? show(inspection.at(at)).evolve({ pointer: at }) : show(inspection.at(at), { pinned: true }).evolve({ pointer: null })),
                Zoomed: ({ factor, offset }) => transform(factor, offset),
                Magnified: ({ factor }) => {
                    const { x, y } = Option.getOrElse(primary, () => ({ x: chart.x + chart.width / 2, y: chart.y + chart.height / 2 }));
                    return transform(factor, { x: x * (1 - factor), y: y * (1 - factor) });
                },
                Keyed: ({ key, shift }) => {
                    const stride = PANS[key];
                    return shift && brush === undefined && zoom !== undefined && stride !== undefined
                        ? transform(1, { x: stride.x * chart.width * STRIDE, y: stride.y * chart.height * STRIDE })
                        : Option.match(inspection.step(primary, key), {
                              onNone: () => $.model,
                              onSome: ({ x, y, ...found }) => {
                                  const from = $.model.drag?.from ?? Option.getOrElse(primary, () => ({ x, y }));
                                  return show(Option.some(inspection.read({ x, y, ...found })), { source: 'keyboard' }).evolve({ pointer: null, drag: shift && brush !== undefined ? { from: { x: from.x, y: from.y }, to: { x, y } } : null });
                              },
                          });
                },
                Committed: () => ($.model.drag === null ? show(reading, { source: 'keyboard', pinned: !$.model.pinned }) : select($.model.drag)),
                Cleared: () => show(Option.none()).evolve({ pointer: null, drag: null }),
                Focused: ({ visible }) =>
                    visible && held === null
                        ? show(
                              Option.map(inspection.step(primary, 'End'), (last) => inspection.read(last)),
                              { source: 'keyboard' },
                          )
                        : $.model,
                Toggled: ({ series }) => $.emit(Events.Toggled({ series })),
                Emphasized: ({ series }) => $.evolve({ emphasis: series }),
                Tabled: ({ open }) => $.evolve({ tabled: open }),
                Ticked: ({ time }) => ($.model.pointer === null || $.model.pinned ? $ : show(inspection.at($.model.pointer))).evolve({ live: Option.map($.model.live, (state) => timeline.advance(state, $.props.data, time, $.reads.environment)) }),
            });
        },
        parts: (p, model) => {
            const { environment } = p.reads;
            const { brush, description, label, selection, zoom } = p.props;
            const { scene, series, raster, below, marks, above, latest: heads, inspection, reading } = drawn({ props: p.props, model, reads: p.reads });
            const { direction, format, locale, theme } = environment;
            const words = texts(locale);
            const { axis, stops } = inspection;
            const across = axis === 'x' ? 'yValue' : 'xValue';
            const text = textOf(format);
            const amount = (point: ChartPoint<D, X, Y>) => {
                const [low, high] = axis === 'x' ? [point.y1Value, point.y2Value] : [point.x1Value, point.x2Value];
                const spans = (axis === 'x' ? point.yInterval : point.xInterval) === 'range' && Predicate.isNumber(low) && Predicate.isNumber(high) && low !== high;
                return value?.(point, environment) ?? (spans ? format.range(low, high) : text(point[across]));
            };
            const read = (found: Pick<ReturnType<typeof inspection.read>, 'value' | 'points'>) => {
                const heading = found.points[0] === undefined ? text(found.value) : (title?.(found.points[0], environment) ?? text(found.value));
                const rows = found.points.map((point) => {
                    const named = series.nameOf(point);
                    const slot = series.slot(named);
                    return { point, slot: slot ?? found.points.length, series: (point.group === null && slot === undefined) || named === heading ? '' : named, color: slot === undefined ? point.color : scene.colors.map(named), value: amount(point) };
                });
                return { value: found.value, title: heading, rows: Array.sortWith(rows, ({ slot }) => slot, Number.Order) };
            };
            const shown = Option.map(reading, (found) => ({ ...read(found), x: found.x, y: found.y, pinned: model.pinned }));
            const spoken = Option.orElse(shown, () => Option.map(Array.last(stops), (last) => read(inspection.read(last))));
            const points = Option.match(reading, { onNone: () => [], onSome: (found) => found.points });
            const focus = Array.head(points).pipe(
                Option.map((primary): ChartFocusState<D, X, Y> => ({ primary, group: points, source: model.source, pinned: model.pinned })),
                Option.getOrNull,
            );
            const names = Array.dedupe(scene.points.map((point) => series.nameOf(point)));
            const position = Option.match(Array.head(points), { onNone: () => stops.length - 1, onSome: (current) => stops.findIndex((stop) => stop[axis] === current[axis]) });

            const surface = p.part('div', (b) =>
                b
                    .attrs({
                        id: p.id('surface'),
                        role: 'slider',
                        tabindex: '0',
                        'aria-label': label,
                        'aria-describedby': description === undefined ? undefined : p.id('description'),
                        'aria-orientation': axis === 'x' ? 'horizontal' : 'vertical',
                        'aria-valuemin': '0',
                        'aria-valuemax': `${Math.max(0, stops.length - 1)}`,
                        'aria-valuenow': `${Math.max(0, position)}`,
                        'aria-valuetext': Option.match(spoken, { onNone: () => words.missing, onSome: ({ title: heading, rows }) => words.reading({ title: heading, rows: rows.length === 0 ? [words.missing] : rows.map((row) => `${row.series} ${row.value}`.trim()) }) }),
                        'data-chart-surface': '',
                    })
                    .onMount(Surface({ axes: brush ?? (zoom === undefined ? axis : 'xy'), zoom: zoom === undefined ? null : { ...Struct.omit(zoom, ['axes']), pan: brush === undefined } }))
                    .on('focus', ({ focusVisible }) => Message.Focused({ visible: focusVisible }))
                    .on(
                        'keydown',
                        HtmlKeyboard.shortcuts([
                            ...KEYS.flatMap((key) => [true, false].map((shift) => ({ key, shift, repeat: true, message: Message.Keyed({ key, shift }) }))),
                            ...(zoom === undefined ? [] : Record.collect(FACTORS, (key, factor) => ({ key, repeat: true, message: Message.Magnified({ factor }) }))),
                            ...['Enter', ' '].map((key) => ({ key, message: Message.Committed() })),
                            { key: 'Escape', message: Message.Cleared() },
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
                        .attrs({ type: 'button', 'aria-pressed': `${names.includes(key)}`, 'data-chart-legend-item': '', style: `--color:${color}` })
                        .on('click', Message.Toggled({ series: key }))
                        .on('pointerenter', Message.Emphasized({ series: key }))
                        .on('pointerleave', Message.Emphasized({ series: null }))
                        .on('focus', Message.Emphasized({ series: key }))
                        .on('blur', Message.Emphasized({ series: null })),
                ),
            }));
            const root = p.part('figure', (b) => b.attrs({ lang: locale.toString(), dir: direction, 'data-chart': '', 'data-live': Option.isSome(model.live) ? '' : undefined, 'data-empty': scene.points.length === 0 ? '' : undefined }));
            const place = ({ x, y, color = 'currentcolor' }: { readonly x: number; readonly y: number; readonly color?: string }, side: 'left' | 'right') => ({ 'data-side': (side === 'left') === (direction === 'rtl') ? 'end' : 'start', style: `--color:${color};--x:${direction === 'rtl' ? 1 - x : x};--y:${y}` });
            const tooltip = p.part('div', (b) => {
                const { x, y } = Option.getOrElse(shown, () => scene.chart);
                return b.attrs({ hidden: Option.isNone(shown) ? '' : undefined, 'aria-hidden': 'true', 'data-chart-tooltip': '', 'data-pinned': model.pinned ? '' : undefined, ...place({ x: x / scene.width, y: y / scene.height }, x > scene.width / 2 ? 'left' : 'right') });
            });
            const leaving = p.part('g', (b) => b.ref(Leaving).attrs({ 'data-chart-marks': '', 'data-ending-style': '' }));
            const measure = axis === 'x' ? 'y' : 'x';
            const opens = model.fades === 0 && scene.scales[measure] !== undefined ? measure : undefined;
            const disclosure = p.part('details', (b) => b.attr('data-chart-table', '').on('toggle', ({ open }) => Message.Tabled({ open })));
            const latest = Record.collect(heads, (heading, held) => ({ ...held, series: heading, text: text(held.value), color: scene.colors.map(heading), x: (scene.chart.x + scene.chart.width) / scene.width, y: (scene.scales['y']?.map(held.value) ?? 0) / scene.height }));

            const plot = <M>(h: Html.H<M>) => {
                const { under, over } = resolveFocusPresentation(scene, focus);
                const scope = `${p.id('scene')}-`;
                const shownMarks = series.dim(focus === null ? marks : showStates(marks, focus), model.emphasis, theme.dimmed);
                const replaced = Option.map(model.leaving, (rows) => compile(environment)(rows)(model.layout)(model.live));
                const band = selection === undefined && model.drag === null ? undefined : inspection.brush(brush ?? 'x', selection ?? {}, model.drag);
                return h.div.attrs({ dir: direction, 'data-chart-plot': '', style: `--ratio:${scene.width}/${scene.height}` }).children(
                    raster !== null && h.div.attrs({ 'data-chart-raster': '', 'data-opens': opens, 'aria-hidden': 'true' }).onMount(Raster({ scene: raster, focus, emphasis: model.emphasis, dimmed: theme.dimmed })),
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
                                .attrs({ 'data-chart-marks': '', 'data-opens': opens, 'data-entering': Option.isSome(replaced) ? '' : undefined })
                                .children(Drawing.layer(h, shownMarks, scope, series)),
                        ),
                        Drawing.layer(h, above, scope, series),
                        Drawing.layer(h, over, scope, series),
                        band !== undefined && h.rect.attrs({ 'data-chart-band': '', x: `${band.x[0]}`, y: `${band.y[0]}`, width: `${band.x[1] - band.x[0]}`, height: `${band.y[1] - band.y[0]}` }),
                    ),
                    surface(h.div),
                );
            };
            const table = <M>(h: Html.H<M>) =>
                disclosure(h.details).children(
                    h.summary(words.table),
                    model.tabled &&
                        h.table.children(
                            h.caption(label),
                            h.thead.children(h.tr.children(h.td, ...names.map((heading) => h.th.attr('scope', 'col').children(heading)))),
                            h.tbody.children(
                                ...stops.map((stop) => {
                                    const { title: heading, rows } = read(inspection.read(stop));
                                    return h.tr.key(stop.key).children(h.th.attr('scope', 'row').children(heading), ...names.map((column) => h.td(rows.find(({ point }) => series.nameOf(point) === column)?.value ?? '')));
                                }),
                            ),
                        ),
                );
            const figure = <M>(h: Html.H<M>) =>
                root(h.figure).children(
                    h.figcaption.children(label, description !== undefined && h.p.id(p.id('description')).children(description)),
                    legend.length > 1 &&
                        h.ul
                            .attrs({ 'data-chart-legend': '', 'aria-label': words.series })
                            .children(...legend.map(({ key, label: entry, color, item }) => h.li.key(key).children((scene.colors.kind ?? 'categorical') === 'categorical' ? item(h.button).children(entry) : h.span.attr('style', `--color:${color}`).children(entry)))),
                    plot(h).children(
                        ...latest.map((edge) =>
                            h.span
                                .key(edge.series)
                                .attrs({ 'aria-hidden': 'true', 'data-chart-latest': '', 'data-trend': `${Math.sign(edge.trend)}`, ...place(edge, 'right') })
                                .children(edge.text),
                        ),
                        tooltip(h.div).children(
                            ...Option.match(shown, { onNone: () => [], onSome: ({ title: heading, rows }) => [h.strong(heading), rows.length === 0 ? h.p(words.missing) : h.dl.children(...rows.map((row) => h.div.key(row.point.key).attr('style', `--color:${row.color}`).children(h.dt(row.series), h.dd(row.value))))] }),
                        ),
                        scene.points.length === 0 && h.p.attr('data-chart-empty', '').children(words.missing),
                    ),
                    table(h),
                );
            return { scene, reading: shown, legend, latest, root, plot, tooltip, table, figure };
        },
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Chart = {
    of: <Data extends object, D, X extends ChartValue, Y extends ChartValue>(grammar: Grammar<Data, D, X, Y, null>) => make(grammar, { start: () => Option.none(), advance: Function.identity, frame: () => ({ frame: null, latest: {}, extensions: new Set() }) }),
    live: <Data extends object, Row, D, X extends ChartValue, Y extends ChartValue>({ track, ...grammar }: Grammar<Data, D, X, Y, ReturnType<LiveWindow<Row>['frame']>> & { readonly track: (data: Data) => Track<Row> }) => {
        const liveOf = Function.memoize((data: Data) => new LiveWindow(track(data)));
        return make(grammar, {
            start: (data) => Option.some(liveOf(data).start()),
            advance: (state, data, time, environment) => liveOf(data).advance(state, time, environment),
            frame: (state, data, { transition }) => {
                const frame = liveOf(data).frame(Option.getOrThrow(state), transition);
                return { frame, latest: frame.latest, extensions: frame.extensions };
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Chart };
