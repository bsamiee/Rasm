import { OpenTui } from '@effect/ui-opentui';
import { type BoxRenderable, CliRenderer, measureEditText, type ProgramStatus } from '@opentui/core';
import { Format } from '@rasm/format/format';
import { Array, Cause, Duration, Effect, Exit, Number, Option, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Component, Mount, Subscription, UiSchema } from 'effect/ui';
import { TuiOverlay } from '#/overlay';
import { TuiTheme } from '#/theme';

// --- [VALUES] --------------------------------------------------------------------------

const format = new Format({});

const BLOCK = { full: 0x25_88, eighths: 8, shade: 0x25_91 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Sample = Schema.TaggedUnion({ Determinate: { value: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), max: Schema.Finite.check(Schema.isGreaterThan(0)), valueText: Schema.optional(Schema.String) }, Indeterminate: { valueText: Schema.optional(Schema.String) } });

const Outcome = Schema.Exit(Schema.Void, Schema.Unknown, Schema.Defect());

const Metrics = Schema.Struct({ cells: Schema.Int, frame: Schema.Option(Schema.Duration), reserve: Schema.Int });

const Progressed = { sample: Schema.Option(Sample), exit: Schema.Option(Outcome) };

const Program = Schema.Struct({ id: Schema.optionalKey(Schema.String), app: Schema.optionalKey(Schema.String) });

const Message = UiSchema.TaggedEnum({ Sampled: { sample: Sample }, Ended: { exit: Outcome }, Ticked: {}, Measured: { metrics: Metrics } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSample = Schema.decodeEffect(Sample);

const phase = ({ sample, exit }: Schema.Struct.Type<typeof Progressed>) => {
    const ratio = Option.flatMap(sample, Sample.match({ Determinate: ({ value, max }) => Option.some(Number.clamp(value / max, { minimum: 0, maximum: 1 })), Indeterminate: () => Option.none() }));
    const told = (fraction: Option.Option<number>) =>
        sample.pipe(
            Option.flatMapNullishOr(({ valueText }) => valueText),
            Option.orElse(() => Option.map(fraction, (share) => format.number(share, { style: 'percent' }))),
        );
    const progress = ratio.pipe(
        Option.map((share) => ({ progress: Math.round(share * 100) })),
        Option.getOrUndefined,
    );
    return Option.match(exit, {
        onNone: () => ({ tone: 'accent-text', ink: 'neutral-text', fraction: ratio, text: told(ratio), status: { state: 'working', ...progress } }) as const,
        onSome: Exit.match({
            onSuccess: () => ({ tone: 'success-text', ink: 'neutral-text', fraction: Option.some(1), text: told(Option.some(1)), status: { state: 'done' } }) as const,
            onFailure: (cause) =>
                ({
                    tone: 'danger-text',
                    ink: 'danger-text',
                    fraction: Option.orElse(ratio, () => Option.some(0)),
                    text: cause.pipe(
                        Cause.prettyErrors,
                        Array.head,
                        Option.map(({ message }) => message),
                    ),
                    status: { state: 'error' },
                }) as const,
        }),
    });
};

const terminal = Option.liftPredicate((context: unknown): context is CliRenderer => context instanceof CliRenderer);

const Report = Mount.make('@rasm/tui/Progress/Report', { args: { program: Program, title: Schema.optional(Schema.String), ...Progressed } }, (node: BoxRenderable, { program }, changes) =>
    Effect.gen(function* () {
        const renderer = yield* Effect.fromOption(terminal(node.ctx));
        yield* Effect.addFinalizer(() => Effect.sync(() => renderer.setProgramStatus({ state: 'clear', ...Struct.pick(program, ['id']) })));
        yield* Stream.runForEach(changes, ({ title, ...progressed }) =>
            Effect.sync(() => {
                const { text, status } = phase(progressed);
                renderer.setProgramStatus({ ...program, ...status, ...(title !== undefined && { title }), ...text.pipe(Option.bindTo('message'), Option.getOrUndefined) } satisfies ProgramStatus);
            }),
        );
    }).pipe(Effect.ignore, Effect.as(Component.noop)),
);

const component = OpenTui.component({
    name: 'Progress',
    props: Schema.Struct({ samples: Schema.declare((value): value is Stream.Stream<(typeof Sample)['Type'], unknown> => Stream.isStream(value)), label: Schema.optional(Schema.String), program: Schema.optional(Program) }),
    model: Schema.Struct({ ...Progressed, tick: Schema.Int, metrics: Schema.Option(Metrics) }),
    message: Message,
    reads: TuiTheme.reads,
}).make({
    init: () => ({ sample: Option.none(), exit: Option.none(), tick: 0, metrics: Option.none() }),
    update: { Sampled: ($, { sample }) => $.evolve({ sample: Option.some(sample) }), Ended: ($, { exit }) => $.evolve({ exit: Option.some(exit) }), Ticked: ($) => $.evolve({ tick: $.model.tick + 1 }), Measured: ($, { metrics }) => $.evolve({ metrics: Option.some(metrics) }) },
    subscriptions: ({ props, model }) => [
        Subscription.make(
            '@rasm/tui/Progress',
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
                Option.filter(() => Option.isNone(phase(model).fraction)),
                Option.toArray,
            )
            .map((frame) => Subscription.make('@rasm/tui/Progress/Pulse', Duration.toMillis(frame), (millis) => Stream.tick(Duration.millis(millis)).pipe(Stream.as(Message.Ticked())))),
    ],
    view: (h, model) => {
        const theme = TuiTheme.from(h.reads);
        const { label, program } = h.props;
        const { tone, ink, fraction, text } = phase(model);
        const { cells, reserve } = Option.getOrElse(model.metrics, () => ({ cells: 0, reserve: 0 }));
        const { fg, bg, ground, shade } = theme.paint({ fg: tone, bg: 'accent-tint', ground: theme.ground, shade: 'muted' });
        const track = bg.equals(ground) ? { glyph: String.fromCodePoint(BLOCK.shade), style: { fg: shade, bg } } : { glyph: ' ', style: { bg } };
        const pulse = Math.min(theme.space('group').x, cells);
        const travel = cells - pulse;
        const { before, eighths } = Option.match(fraction, { onNone: () => ({ before: travel - Math.abs(travel - (model.tick % Math.max(1, 2 * travel))), eighths: BLOCK.eighths * pulse }), onSome: (share) => ({ before: 0, eighths: Math.round(share * BLOCK.eighths * cells) }) });
        const remainder = eighths % BLOCK.eighths;
        const fill = String.fromCodePoint(BLOCK.full).repeat((eighths - remainder) / BLOCK.eighths) + (remainder === 0 ? '' : String.fromCodePoint(BLOCK.full + BLOCK.eighths - remainder));
        const trough = (width: number) => h.span.style(track.style).children(track.glyph.repeat(width));
        const root = h.box.style(theme.stack('row', 'item')).children(
            label !== undefined && h.text.style({ ...theme.text('secondary'), flexShrink: 0 }).children(label),
            h.box
                .style({ flexGrow: 1, flexBasis: 0 })
                .onMount(
                    TuiOverlay.measure().pipe(Mount.map((node) => Message.Measured({ metrics: { cells: node.width, frame: Option.map(terminal(node.ctx), ({ targetFps }) => Duration.seconds(1 / targetFps)), reserve: measureEditText(format.number(1, { style: 'percent' }), { widthMethod: node.ctx.widthMethod }) } }))),
                )
                .children(h.text.style({ wrapMode: 'none' }).children(trough(before), h.span.style({ fg, bg }).children(fill), trough(cells - before - fill.length))),
            Option.toArray(text).map((shown) => h.text.style({ ...theme.text(ink), minWidth: reserve, flexShrink: 0, textAlign: 'right' }).children(shown)),
        );
        return UndefinedOr.match(program, { onUndefined: () => root, onDefined: (held) => root.onMount(Report({ program: held, title: label, sample: model.sample, exit: model.exit })) });
    },
});

const Progress = Object.assign(component, { Sample });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Progress };
