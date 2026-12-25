import { Move } from '@rasm/web-interaction/pointer/move';
import { PanZoom } from '@rasm/web-motion/gestures/pan-zoom';
import { Equal, Function, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { HtmlMount } from 'effect/ui/html';
import { ChartInspection } from '#/inspection';

// --- [VALUES] --------------------------------------------------------------------------

const REST = { factor: 1, x: 0, y: 0 };

// --- [TYPES] ---------------------------------------------------------------------------

const Font = Schema.Struct({ family: Schema.String, size: Schema.Finite, weight: Schema.String, style: Schema.String, spacing: Schema.Finite });

const messages = { Measured: { width: Schema.Finite, height: Schema.Finite, font: Font }, Shown: { shown: Schema.Boolean }, Moved: { event: Move.Event }, Pressed: { at: ChartInspection.Position }, Unfocused: {}, Zoomed: { factor: Schema.Finite, offset: ChartInspection.Position } };

const Message = UiSchema.TaggedEnum(messages);

const Args = Schema.Struct({ axes: ChartInspection.Axes, zoom: Schema.NullOr(Schema.Struct({ pan: Schema.Boolean, wheelSpeed: Schema.optionalKey(Schema.Finite) })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const toScreen = ({ origin, delta, factor }: typeof PanZoom.Change.Type) => ({ factor, x: origin.x * (1 - factor) + delta.x, y: origin.y * (1 - factor) + delta.y });

const zooms = (node: HTMLElement, options: NonNullable<(typeof Args.Type)['zoom']>) =>
    PanZoom.stream(node, options).pipe(
        Stream.mapAccum(Function.constant(REST), (last, event) => {
            const next = PanZoom.Event.match(event, { Tapped: () => last, Previewed: ({ change }) => toScreen(change), Committed: ({ change }) => toScreen(change), Cancelled: () => REST });
            const factor = next.factor / last.factor;
            const step = Message.Zoomed({ factor, offset: { x: next.x - factor * last.x, y: next.y - factor * last.y } });
            return [event._tag === 'Previewed' ? next : REST, Equal.equals(next, last) ? [] : [step]] as const;
        }),
    );

const fontOf = (node: HTMLElement) => {
    const { fontFamily, fontSize, fontWeight, fontStyle, letterSpacing } = getComputedStyle(node);
    return { family: fontFamily, size: Number.parseFloat(fontSize), weight: fontWeight, style: fontStyle, spacing: Number.parseFloat(letterSpacing) || 0 };
};

const ChartControl = Object.assign(
    Mount.makeStream('ChartControl', { args: Args }, (node: HTMLElement, args, changes) => {
        const move = ({ axes, zoom }: typeof Args.Type) => ({ hover: true, pinch: zoom === null, axis: ({ x: 'inline', y: 'block', xy: undefined } as const)[axes] });
        return Stream.mergeAll<typeof Message.Type, never, never>(
            [
                Stream.zipLatestWith(HtmlMount.size(node), Stream.fromEventListener(document.fonts, 'loadingdone').pipe(Stream.prepend([null])), (size) => ({ ...size, font: fontOf(node) })).pipe(
                    Stream.filter(({ width, height }) => width > 0 && height > 0),
                    Stream.map((layout) => Message.Measured(layout)),
                ),
                HtmlMount.onScreen(node, {}).pipe(Stream.map((shown) => Message.Shown({ shown }))),
                Move.stream(node, move(args), Stream.map(changes, move)).pipe(Stream.map((event) => Message.Moved({ event }))),
                Stream.fromEventListener<PointerEvent>(node, 'click').pipe(Stream.map(({ offsetX, offsetY }) => Message.Pressed({ at: { x: offsetX, y: offsetY } }))),
                Stream.fromEventListener(node, 'blur').pipe(
                    Stream.filter(() => node.ownerDocument.activeElement !== node),
                    Stream.map(() => Message.Unfocused()),
                ),
                changes.pipe(
                    Stream.map(({ zoom }) => zoom),
                    Stream.changes,
                    Stream.switchMap((zoom) => (zoom === null ? Stream.empty : zooms(node, zoom))),
                ),
            ],
            { concurrency: 'unbounded' },
        );
    }),
    { messages },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChartControl };
