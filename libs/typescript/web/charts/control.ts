import { CoordinateSpace } from '@rasm/web-interaction/coordinate-space';
import { Move } from '@rasm/web-interaction/pointer/move';
import { SynchronousStream } from '@rasm/web-interaction/synchronous-stream';
import { PanZoom } from '@rasm/web-motion/gestures/pan-zoom';
import { Predicate, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { HtmlMount } from 'effect/ui/html';
import { Dismissal } from 'effect/ui/kit';
import { ChartInspection } from '#/inspection';

// --- [TYPES] ---------------------------------------------------------------------------

const Font = Schema.Struct({ family: Schema.String, size: Schema.Finite, weight: Schema.String, style: Schema.String, spacing: Schema.Finite });
const Room = Schema.Struct({ minimum: Schema.Finite, maximum: Schema.Finite });
const Zoom = Schema.Struct({ wheelSpeed: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))), room: Schema.Struct({ x: Room, y: Room }) });
const Args = Schema.Struct({ axes: ChartInspection.Axes, zoom: Schema.NullOr(Zoom), inside: Schema.NullOr(Schema.String) });

const messages = {
    Measured: { width: Schema.Finite, height: Schema.Finite, font: Font },
    Shown: { isOnScreen: Schema.Boolean },
    Moved: { event: Move.Event },
    Pressed: { position: ChartInspection.Position },
    Unfocused: {},
    Zoomed: { origin: ChartInspection.Position, delta: ChartInspection.Position, factor: Schema.Finite, ended: Schema.Boolean },
    Reset: {},
    Dismissed: {},
};

const Message = UiSchema.TaggedEnum(messages);

// --- [OPERATIONS] ----------------------------------------------------------------------

const fontOf = (node: HTMLElement) => {
    const { fontFamily, fontSize, fontWeight, fontStyle, letterSpacing } = getComputedStyle(node);
    return { family: fontFamily, size: Number.parseFloat(fontSize), weight: fontWeight, style: fontStyle, spacing: Number.parseFloat(letterSpacing) || 0 };
};

const whileGiven = <A, B>(values: Stream.Stream<A | null>, run: (first: A, next: Stream.Stream<A>) => Stream.Stream<B>) =>
    values.pipe(
        Stream.changesWith((one, other) => (one === null) === (other === null)),
        Stream.switchMap((first) => (first === null ? Stream.empty : run(first, Stream.filter(values, Predicate.isNotNull)))),
    );

const zooms = (node: HTMLElement, first: typeof Zoom.Type, changes: Stream.Stream<typeof Zoom.Type>) => {
    const options = ({ room, ...speed }: typeof Zoom.Type) => ({ pan: false, scroll: room, ...speed });
    const reports = (event: typeof PanZoom.Event.Type): readonly (typeof Message.Type)[] =>
        PanZoom.Event.match(event, {
            Tapped: ({ count }) => (count === 2 ? [Message.Reset()] : []),
            Previewed: ({ change: { origin, delta, factor } }) => [Message.Zoomed({ origin, delta, factor, ended: false })],
            Committed: ({ change: { origin, delta, factor } }) => [Message.Zoomed({ origin, delta, factor, ended: true })],
            Cancelled: () => [Message.Zoomed({ origin: { x: 0, y: 0 }, delta: { x: 0, y: 0 }, factor: 1, ended: true })],
        });
    return PanZoom.stream(node, options(first), Stream.map(changes, options)).pipe(Stream.map(reports), Stream.flattenIterable);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const ChartControl = Object.assign(
    Mount.makeStream('ChartControl', { args: Args }, (node: HTMLElement, args, changes) => {
        const space = new CoordinateSpace(node);
        const move = ({ axes, zoom }: typeof Args.Type) => ({ hover: true, pinch: zoom === null, axis: ({ x: 'inline', y: 'block', xy: undefined } as const)[axes] });
        const dismissal = (insideSelector: string) => ({ insideSelector, reasons: ['escape-key', 'outside-press'] as const });
        return SynchronousStream.merge<typeof Message.Type, never, never>([
            Stream.zipLatestWith(HtmlMount.size(node), Stream.fromEventListener(document.fonts, 'loadingdone').pipe(Stream.prepend([null])), (size) => ({ ...size, font: fontOf(node) })).pipe(
                Stream.filter(({ width, height }) => width > 0 && height > 0),
                Stream.map((layout) => Message.Measured(layout)),
            ),
            HtmlMount.onScreen(node, {}).pipe(Stream.map((isOnScreen) => Message.Shown({ isOnScreen }))),
            Move.stream(node, move(args), Stream.map(changes, move)).pipe(Stream.map((event) => Message.Moved({ event }))),
            Stream.fromEventListener<PointerEvent>(node, 'click').pipe(
                Stream.map(({ clientX, clientY }) => {
                    const { x, y } = space.fromClient().transformPoint({ x: clientX, y: clientY });
                    return Message.Pressed({ position: { x, y } });
                }),
            ),
            Stream.fromEventListener(node, 'blur').pipe(
                Stream.filter(() => node.ownerDocument.activeElement !== node),
                Stream.map(() => Message.Unfocused()),
            ),
            whileGiven(
                Stream.map(changes, ({ zoom }) => zoom),
                (zoom, next) => zooms(node.parentElement ?? node, zoom, next),
            ),
            whileGiven(
                Stream.map(changes, ({ inside }) => inside),
                (inside, next) => Dismissal.trackDismissal(node, dismissal(inside), Stream.map(next, dismissal)).pipe(Stream.map(() => Message.Dismissed())),
            ),
        ]);
    }),
    { messages, Zoom: Schema.Struct({ axes: ChartInspection.Axes, step: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(1))), wheelSpeed: Zoom.fields.wheelSpeed }) },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChartControl };
