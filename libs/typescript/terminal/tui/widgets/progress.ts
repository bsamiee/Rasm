import { OpenTui } from '@effect/ui-opentui';
import { type BoxRenderable, CliRenderer, measureEditText, type ProgramStatus } from '@opentui/core';
import { Array, Cause, Duration, Effect, Exit, Number, Option, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { Component, Mount, Subscription, UiSchema } from 'effect/ui';
import { TuiScreen } from '#/screen';
import { TuiTheme } from '#/theme';

// --- [VALUES] --------------------------------------------------------------------------

const BLOCK = { full: 0x25_88, eighths: 8, shade: 0x25_91 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Sample = Schema.TaggedUnion({ Determinate: { value: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), max: Schema.Finite.check(Schema.isGreaterThan(0)), valueText: Schema.optional(Schema.String) }, Indeterminate: { valueText: Schema.optional(Schema.String) } });

const Metrics = Schema.Struct({ cells: Schema.Int, frame: Schema.Option(Schema.Duration), widthMethod: Schema.Literals(['wcwidth', 'unicode', 'unicode-wide']) });

const State = Schema.Struct({ sample: Schema.Option(Sample), exit: Schema.Option(Schema.Exit(Schema.Void, Schema.Unknown, Schema.Defect())), tick: Schema.Int, run: Schema.Int, metrics: Schema.Option(Metrics) });

const Message = UiSchema.TaggedEnum({ Sampled: { sample: Sample }, Ended: { exit: State.fields.exit.value }, Ticked: {}, Restarted: {}, Measured: { metrics: Metrics } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSample = Schema.decodeEffect(Sample);

const terminal = Option.liftPredicate((context: unknown): context is CliRenderer => context instanceof CliRenderer);

const fractionOf = ({ sample, exit }: Pick<typeof State.Type, 'sample' | 'exit'>): Option.Option<number> => {
    const reached = Option.flatMap(sample, Sample.match({ Determinate: ({ value, max }) => Option.some(Number.clamp(value / max, { minimum: 0, maximum: 1 })), Indeterminate: () => Option.none() }));
    return Option.match(exit, { onNone: () => reached, onSome: Exit.match({ onSuccess: () => Option.some(1), onFailure: () => Option.orElseSome(reached, () => 0) }) });
};

const Report = Mount.make('@rasm/tui/Progress/Report', { args: { status: Schema.declare((value): value is ProgramStatus => Schema.is(Schema.Struct({ state: Schema.String }))(value)) } }, (node: BoxRenderable, { status: { id } }, changes) =>
    Effect.gen(function* () {
        const renderer = yield* Effect.fromOption(terminal(node.ctx));
        yield* Effect.addFinalizer(() => Effect.sync(() => renderer.setProgramStatus({ state: 'clear', ...(id !== undefined && { id }) })));
        yield* Stream.runForEach(changes, ({ status }) => Effect.sync(() => renderer.setProgramStatus(status)));
    }).pipe(Effect.ignore, Effect.as(Component.noop)),
);

const TuiProgress = OpenTui.component({
    name: 'Progress',
    props: Schema.Struct({ samples: Schema.declare((value): value is Stream.Stream<(typeof Sample)['Type'], unknown> => Stream.isStream(value)), label: Schema.optional(Schema.String), programStatus: Schema.optional(Schema.Struct(Struct.Record(['id', 'app'], Schema.optionalKey(Schema.String)))) }),
    model: State,
    message: Message,
    reads: TuiTheme.reads,
}).make({
    init: () => ({ sample: Option.none(), exit: Option.none(), tick: 0, run: 0, metrics: Option.none() }),
    onPropsChange: ({ samples }, previous) => (samples === previous.samples ? undefined : Message.Restarted()),
    update: {
        Sampled: ($, { sample }) => $.evolve({ sample: Option.some(sample) }),
        Ended: ($, { exit }) => $.evolve({ exit: Option.some(exit) }),
        Restarted: ($) => $.evolve({ sample: Option.none(), exit: Option.none(), run: $.model.run + 1 }),
        Ticked: ($) => $.evolve({ tick: $.model.tick + 1 }),
        Measured: ($, { metrics }) => $.evolve({ metrics: Option.some(metrics) }),
    },
    subscriptions: ({ props, model }) => [
        Subscription.make('@rasm/tui/Progress', model.run, () =>
            props.samples.pipe(
                Stream.mapEffect((sample) => decodeSample(sample)),
                Stream.map((sample) => Message.Sampled({ sample })),
                Stream.concat(Stream.succeed(Message.Ended({ exit: Exit.void }))),
                Stream.catchCause((cause) => Stream.succeed(Message.Ended({ exit: Exit.failCause(cause) }))),
            ),
        ),
        ...model.metrics
            .pipe(
                Option.flatMap(({ frame }) => frame),
                Option.filter(() => Option.isNone(fractionOf(model))),
                Option.toArray,
            )
            .map((frame) => Subscription.make('@rasm/tui/Progress/Pulse', Duration.toMillis(frame), (millis) => Stream.unwrap(TerminalCapabilities.TerminalCapabilities.useSync(({ canAnimate }) => (canAnimate ? Stream.tick(Duration.millis(millis)) : Stream.never))).pipe(Stream.as(Message.Ticked())))),
    ],
    view: (h, model) => {
        const theme = TuiTheme.from(h.reads);
        const { label, programStatus } = h.props;
        const percent = (share: number) => theme.format.number(share, { style: 'percent', maximumFractionDigits: 0 });
        const { cells, widthMethod } = Option.getOrElse(model.metrics, () => ({ cells: 0, widthMethod: 'unicode' as const }));
        const fraction = fractionOf(model);
        const statusText = model.sample.pipe(
            Option.flatMapNullishOr(({ valueText }) => valueText),
            Option.orElse(() => Option.map(fraction, percent)),
        );
        const { barRole, textRole, text, status } = Option.match(model.exit, {
            onNone: () => ({ barRole: 'accent-text', textRole: 'neutral-text', text: statusText, status: { state: 'working', ...Option.getOrUndefined(Option.map(fraction, (share) => ({ progress: Math.round(share * 100) }))) } }) as const,
            onSome: Exit.match({
                onSuccess: () => ({ barRole: 'success-text', textRole: 'neutral-text', text: statusText, status: { state: 'done' } }) as const,
                onFailure: (cause) =>
                    ({
                        barRole: 'danger-text',
                        textRole: 'danger-text',
                        text: cause.pipe(
                            Cause.prettyErrors,
                            Array.head,
                            Option.map(({ message }) => message),
                        ),
                        status: { state: 'error' },
                    }) as const,
            }),
        });
        const { fg, bg, ground, shade } = theme.paint({ fg: barRole, bg: 'accent-tint', ground: theme.ground, shade: 'muted' });
        const track = bg.equals(ground) ? { glyph: String.fromCodePoint(BLOCK.shade), style: { fg: shade, bg } } : { glyph: ' ', style: { bg } };
        const pulse = Math.min(theme.space('group').x, cells);
        const travel = cells - pulse;
        const { before, eighths } = Option.match(fraction, { onNone: () => ({ before: travel - Math.abs(travel - (model.tick % Math.max(1, 2 * travel))), eighths: BLOCK.eighths * pulse }), onSome: (share) => ({ before: 0, eighths: Math.round(share * BLOCK.eighths * cells) }) });
        const remainder = eighths % BLOCK.eighths;
        const fill = String.fromCodePoint(BLOCK.full).repeat((eighths - remainder) / BLOCK.eighths) + (remainder === 0 ? '' : String.fromCodePoint(BLOCK.full + BLOCK.eighths - remainder));
        const drawTrack = (width: number) => h.span.style(track.style).children(track.glyph.repeat(width));
        const root = h.box.style(theme.stack('row', 'item')).children(
            label !== undefined && h.text.style({ ...theme.text('secondary'), flexShrink: 0 }).children(label),
            h.box
                .style({ flexGrow: 1, flexBasis: 0 })
                .onMount(TuiScreen.measure().pipe(Mount.map(({ width, ctx }) => Message.Measured({ metrics: { cells: width, widthMethod: ctx.widthMethod, frame: Option.map(terminal(ctx), ({ targetFps }) => Duration.seconds(1 / targetFps)) } }))))
                .children(h.text.style({ wrapMode: 'none' }).children(drawTrack(before), h.span.style({ fg, bg }).children(fill), drawTrack(cells - before - fill.length))),
            Option.toArray(text).map((shown) => h.text.style({ ...theme.text(textRole), minWidth: measureEditText(percent(1), { widthMethod }), flexShrink: 0, textAlign: 'right' }).children(shown)),
        );
        return UndefinedOr.match(programStatus, { onUndefined: () => root, onDefined: (record) => root.onMount(Report({ status: { ...record, ...status, ...(label !== undefined && { title: label }), ...text.pipe(Option.bindTo('message'), Option.getOrUndefined) } })) });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiProgress };
