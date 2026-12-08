import { OpenTui } from '@effect/ui-opentui';
import { type BoxRenderable, CliRenderer, measureEditText, type ProgramStatus } from '@opentui/core';
import { ColorScheme } from '@rasm/color/scheme';
import { Format } from '@rasm/format/format';
import { Array, Cause, Duration, Effect, Exit, Number, Option, pipe, Queue, Schema, Stream, Struct } from 'effect';
import { Component, Mount, Subscription, UiSchema } from 'effect/ui';
import { Theme } from '#/theme';

// --- [CONSTANTS] -----------------------------------------------------------------------

const format = new Format({});

const BLOCK = { full: 0x25_88, eighths: 8, shade: 0x25_91 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Sample = Schema.TaggedUnion({
    Determinate: { value: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), max: Schema.Finite.check(Schema.isGreaterThan(0)), valueText: Schema.optionalKey(Schema.String) },
    Indeterminate: { valueText: Schema.optionalKey(Schema.String) },
});

const Outcome = Schema.Exit(Schema.Void, Schema.Unknown, Schema.Defect());

const Metrics = Schema.Struct({ cells: Schema.Int, frame: Schema.Option(Schema.Duration), reserve: Schema.Int });

const ProgramRecord = Schema.Struct({ id: Schema.optionalKey(Schema.String), app: Schema.optionalKey(Schema.String) });

const Message = UiSchema.TaggedEnum({ Sampled: { sample: Sample }, Ended: { exit: Outcome }, Ticked: {}, Measured: { metrics: Metrics } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const phase = ({ sample, exit }: { readonly sample: Option.Option<(typeof Sample)['Type']>; readonly exit: Option.Option<(typeof Outcome)['Type']> }) => {
    const ratio = Option.flatMap(sample, Sample.match({ Determinate: ({ value, max }) => Option.some(Number.clamp(value / max, { minimum: 0, maximum: 1 })), Indeterminate: () => Option.none() }));
    const valueText = Option.flatMap(sample, ({ valueText: text }) => Option.fromUndefinedOr(text));
    const told = (fraction: Option.Option<number>) => Option.orElse(valueText, () => Option.map(fraction, (share) => format.number(share, { style: 'percent' })));
    return Option.match(exit, {
        onNone: () => ({ tone: 'accent', ink: 'foreground', fraction: ratio, text: told(ratio), status: { state: 'working', ...Option.match(ratio, { onNone: () => ({}), onSome: (share) => ({ progress: Math.round(share * 100) }) }) } }) as const,
        onSome: Exit.match({
            onSuccess: () => ({ tone: 'success', ink: 'foreground', fraction: Option.some(1), text: told(Option.some(1)), status: { state: 'done' } }) as const,
            onFailure: (cause) =>
                ({
                    tone: 'danger',
                    ink: 'danger',
                    fraction: Option.orElse(ratio, () => Option.some(0)),
                    text: pipe(
                        Cause.prettyErrors(cause),
                        Array.head,
                        Option.map(({ message }) => message),
                    ),
                    status: { state: 'error' },
                }) as const,
        }),
    });
};

const host = (node: BoxRenderable) => Option.filter(Option.some<unknown>(node.ctx), Schema.is(Schema.instanceOf(CliRenderer)));

const Measure = Mount.makeStream('@rasm/tui/Progress/Measure', {}, (node: BoxRenderable) =>
    Stream.callback<(typeof Metrics)['Type']>((queue) => {
        const report = () => {
            Queue.offerUnsafe(queue, {
                cells: node.width,
                frame: Option.map(host(node), ({ targetFps }) => Duration.seconds(1 / targetFps)),
                reserve: measureEditText(format.number(1, { style: 'percent' }), { widthMethod: node.ctx.widthMethod }),
            });
        };
        return Effect.acquireRelease(
            Effect.sync(() => {
                report();
                node.on('resize', report);
            }),
            () =>
                Effect.sync(() => {
                    node.off('resize', report);
                }),
        );
    }),
);

const Report = Mount.make('@rasm/tui/Progress/Record', { args: { record: ProgramRecord, label: Schema.optional(Schema.String), sample: Schema.Option(Sample), exit: Schema.Option(Outcome) } }, (node: BoxRenderable, { record }, changes) =>
    Option.match(host(node), {
        onNone: () => Effect.succeed(Component.noop),
        onSome: (renderer) =>
            changes.pipe(
                Stream.runForEach(({ label, sample, exit }) =>
                    Effect.sync(() => {
                        const { text, status } = phase({ sample, exit });
                        renderer.setProgramStatus({ ...record, ...Option.fromUndefinedOr(label).pipe(Option.match({ onNone: () => ({}), onSome: (title) => ({ title }) })), ...Option.match(text, { onNone: () => ({}), onSome: (message) => ({ message }) }), ...status } satisfies ProgramStatus);
                    }),
                ),
                Effect.ensuring(
                    Effect.sync(() => {
                        renderer.setProgramStatus({ state: 'clear', ...Struct.pick(record, ['id']) });
                    }),
                ),
                Effect.as(Component.noop),
            ),
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const component = OpenTui.component({
    name: 'Progress',
    props: Schema.Struct({
        samples: Schema.declare((value): value is Stream.Stream<(typeof Sample)['Type'], unknown> => Stream.isStream(value)),
        label: Schema.optionalKey(Schema.String),
        ground: Schema.optionalKey(ColorScheme.Ground),
        record: Schema.optionalKey(ProgramRecord),
    }),
    model: Schema.Struct({ sample: Schema.Option(Sample), exit: Schema.Option(Outcome), tick: Schema.Int, metrics: Schema.Option(Metrics) }),
    message: Message,
    reads: { theme: Theme.shared },
}).make({
    init: () => ({ sample: Option.none(), exit: Option.none(), tick: 0, metrics: Option.none() }),
    update: {
        Sampled: ($, { sample }) => $.evolve({ sample: Option.some(sample) }),
        Ended: ($, { exit }) => $.evolve({ exit: Option.some(exit) }),
        Ticked: ($) => $.evolve({ tick: $.model.tick + 1 }),
        Measured: ($, { metrics }) => $.evolve({ metrics: Option.some(metrics) }),
    },
    subscriptions: ({ props, model }) => [
        Subscription.make(
            '@rasm/tui/Progress',
            props.samples.pipe(
                Stream.mapEffect((sample) => Schema.decodeEffect(Sample)(sample)),
                Stream.map((sample) => Message.Sampled({ sample })),
                Stream.concat(Stream.succeed(Message.Ended({ exit: Exit.void }))),
                Stream.catchCause((cause) => Stream.succeed(Message.Ended({ exit: Exit.failCause(cause) }))),
            ),
        ),
        ...model.metrics.pipe(
            Option.flatMap(({ frame }) => frame),
            Option.filter(() => Option.isNone(phase(model).fraction)),
            Option.map((frame) => Subscription.make('@rasm/tui/Progress/Pulse', Duration.toMillis(frame), (millis) => Stream.tick(Duration.millis(millis)).pipe(Stream.as(Message.Ticked())))),
            Option.toArray,
        ),
    ],
    view: (h, model) => {
        const { theme } = h.reads;
        const { label, ground = Array.headNonEmpty(ColorScheme.Ground.literals), record } = h.props;
        const { tone, ink, fraction, text } = phase(model);
        const { cells, reserve } = Option.getOrElse(model.metrics, () => ({ cells: 0, reserve: 0 }));
        const trough = theme.color('highlight', ground);
        const track = trough.equals(theme.color(ground, ground)) ? { glyph: String.fromCodePoint(BLOCK.shade), style: { fg: theme.color('muted', ground), bg: trough } } : { glyph: ' ', style: { bg: trough } };
        const pulse = Math.min(theme.space('group').x, cells);
        const travel = cells - pulse;
        const { before, eighths } = Option.match(fraction, {
            onNone: () => ({ before: travel - Math.abs(travel - (model.tick % Math.max(1, 2 * travel))), eighths: BLOCK.eighths * pulse }),
            onSome: (share) => ({ before: 0, eighths: Math.round(share * BLOCK.eighths * cells) }),
        });
        const filled = Math.ceil(eighths / BLOCK.eighths);
        const root = h.box.style(theme.stack('row', 'item')).children(
            ...Option.fromUndefinedOr(label).pipe(
                Option.map((shown) => h.text.style({ ...theme.text('secondary', { ground }), flexShrink: 0 }).children(shown)),
                Option.toArray,
            ),
            h.box
                .style({ flexGrow: 1, flexBasis: 0 })
                .onMount(Measure().pipe(Mount.map((metrics) => Message.Measured({ metrics }))))
                .children(
                    h.text
                        .style({ wrapMode: 'none' })
                        .children(
                            h.span.style(track.style).children(track.glyph.repeat(before)),
                            h.span.style({ fg: theme.color(tone, ground), bg: trough }).children(Array.makeBy(filled, (cell) => String.fromCodePoint(BLOCK.full + Math.max(0, BLOCK.eighths * (cell + 1) - eighths))).join('')),
                            h.span.style(track.style).children(track.glyph.repeat(cells - before - filled)),
                        ),
                ),
            ...text.pipe(
                Option.map((shown) => h.text.style({ ...theme.text(ink, { ground }), minWidth: reserve, flexShrink: 0, textAlign: 'right' }).children(shown)),
                Option.toArray,
            ),
        );
        return Option.fromUndefinedOr(record).pipe(
            Option.match({
                onNone: () => root,
                onSome: (held) => root.onMount(Report({ record: held, label, sample: model.sample, exit: model.exit })),
            }),
        );
    },
});

const Progress = Object.assign(component, { Sample });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Progress };
