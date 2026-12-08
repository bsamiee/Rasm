import { Duration, Predicate, Schema, SchemaTransformation, Struct } from 'effect';
import { Instance } from '#/application/instance';
import { Capture } from '#/capture';
import { Default } from '#/default';
import { ApplicationFailure } from '#/errors';
import { Element } from '#/interface/element';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLANE = 2_147_483_647;
const DEADLINE = Duration.minutes(2);

// --- [MODELS] --------------------------------------------------------------------------

const Span = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: Duration.toMillis(DEADLINE) })).pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.durationFromMillis));
const Pressure = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const Tilt = Schema.Finite.check(Schema.isBetween({ minimum: -1, maximum: 1 }));
const Sample = Schema.Union([Schema.Tuple([Schema.Finite, Schema.Finite]), Schema.Tuple([Schema.Finite, Schema.Finite, Pressure]), Schema.Tuple([Schema.Finite, Schema.Finite, Pressure, Tilt, Tilt])]);
const isSample = Schema.is(Sample);
const paced = Schema.makeFilter(
    ({ hold = Duration.zero, count = 1, every, jitter = Duration.zero }: { readonly hold?: Duration.Duration; readonly count?: number; readonly every?: Duration.Duration; readonly jitter?: Duration.Duration }) =>
        (every ?? Duration.zero).pipe(Duration.times(count - 1), Duration.sum(hold), Duration.isLessThanOrEqualTo(DEADLINE)) && (every === undefined ? Duration.isZero(jitter) : Duration.isGreaterThanOrEqualTo(every, Duration.sum(hold, jitter))),
    { expected: `run within ${Duration.format(DEADLINE)}, jitter only with every, every at least hold plus jitter` },
);
const pointed = Schema.makeFilter(
    ({ pointer, path = [], button, by, count = 1 }: { readonly pointer?: unknown; readonly path?: readonly unknown[]; readonly button?: string; readonly by?: readonly [number, number]; readonly count?: number }) => {
        const points = [pointer, ...path].filter(isSample);
        const pens = new Set(points.map((point) => point.length > 2));
        const planar = points.every(([x, y]) => Math.abs(x) <= PLANE && Math.abs(y) <= PLANE);
        const reach = by === undefined ? 1 : Math.round(Math.max(Math.abs(by[0]), Math.abs(by[1])));
        return planar && reach >= 1 && reach < PLANE && (path.length === 0 || (by === undefined && count === 1)) && (!pens.has(true) || (points.length === path.length + 1 && !pens.has(false) && by === undefined && (button ?? 'left') === 'left'));
    },
    { expected: 'coordinates within 32 bits, by of 1 or more, path without by or count, pen data on every point of a left press without by' },
);
const Timing = {
    hold: Schema.optionalKey(Span),
    count: Schema.optionalKey(Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: Duration.toMillis(DEADLINE) }))),
    every: Schema.optionalKey(Span),
    jitter: Schema.optionalKey(Span),
    edge: Schema.optionalKey(Schema.Literals(['down', 'up'])),
};
const input = <Position extends Schema.Top>(position: Position) =>
    Schema.Struct({
        pointer: position,
        path: position.pipe(Schema.Array, Schema.optionalKey),
        button: Schema.optionalKey(Schema.Literals(['left', 'right', 'middle', 'none'])),
        by: Schema.optionalKey(Schema.Tuple([Schema.Finite, Schema.Finite])),
        unit: Schema.optionalKey(Schema.Literals(['pixel', 'line'])),
        modifiers: Element.Shortcut.fields.modifiers,
        ...Timing,
    }).check(pointed, paced);
const Kind = Schema.Literals(['source', 'accessibility', 'process', 'window', 'focused', 'system']);
const Route = Object.assign(Schema.TaggedUnion({ source: { member: Schema.String, approximated: Schema.Array(Schema.String) }, process: { receiver: Schema.optionalKey(Schema.Int) }, window: { number: Element.WindowNumber }, focused: { number: Element.WindowNumber }, system: {} }), { Kind });
const from = Schema.optionalKey(Kind.pick(['accessibility', 'process', 'window', 'focused', 'system']));
const Step = Schema.Union([
    Schema.TaggedStruct('key', {
        key: Schema.optionalKey(Element.Shortcut.fields.key),
        text: Schema.optionalKey(Schema.NonEmptyString),
        modifiers: Element.Shortcut.fields.modifiers,
        at: Schema.optionalKey(Element.Ref),
        ...Timing,
        from,
    }).check(
        paced,
        Schema.makeFilter(
            ({ key, text, modifiers = [], hold = Duration.zero, edge }: { readonly key?: unknown; readonly text?: string; readonly modifiers?: readonly (typeof Element.Modifier.Type)[]; readonly hold?: Duration.Duration; readonly edge?: string }) =>
                (key !== undefined) !== (text !== undefined) && (text === undefined || Element.isSingleGrapheme(text) || (Duration.isZero(hold) && edge === undefined && !modifiers.some((modifier) => modifier === 'command' || modifier === 'control'))),
            { expected: 'key or text; multi-character text cannot use hold, edge, command, or control' },
        ),
    ),
    input(Schema.Union([Element.Ref, Sample])).mapFields((fields) => ({ _tag: Schema.tag('pointer'), ...fields, windows: Element.WindowNumber.pipe(Schema.Array, Schema.optionalKey), from }), { unsafePreserveChecks: true }),
    Schema.TaggedStruct('press', {
        at: Element.Ref,
        action: Schema.optionalKey(Schema.String),
        to: Schema.optionalKey(Schema.Union([Element.Value, Element.Frame])),
        range: Schema.optionalKey(Schema.Union([Schema.Tuple([Schema.Natural, Schema.Natural]), Schema.String])),
        from,
    }).check(
        Schema.makeFilter(({ action, to, range }) => action !== 'AXRaise' && (range === undefined || to === undefined || Predicate.isString(to)), {
            expected: 'action other than AXRaise, and to as text beside range',
        }),
    ),
    Schema.TaggedStruct('hold', { modifiers: Schema.NonEmptyArray(Element.Modifier), hold: Span }),
]).pipe(Schema.toTaggedUnion('_tag'));
const StepOutcome = Schema.Struct({
    proof: Schema.Literals(['accepted', 'change', 'value', 'scrollLimit', 'delivered', 'posted', 'unanswered', 'exit', 'unchanged']),
    route: Schema.optionalKey(Route),
    tried: Default.list(Schema.Struct({ route: Kind, failure: ApplicationFailure.Stated })),
    activation: Schema.optionalKey(Instance.ActivationState),
    popUps: Default.list(Schema.Struct({ window: Element.WindowNumber, closed: Schema.Boolean })),
    scrolled: Schema.optionalKey(Schema.Struct({ horizontal: Schema.optionalKey(Schema.Finite), vertical: Schema.optionalKey(Schema.Finite), rows: Schema.optionalKey(Schema.Int), showing: Schema.Array(Schema.Struct({ index: Schema.Int, label: Schema.optionalKey(Schema.String) })) })),
    resolved: Schema.optionalKey(Schema.Struct({ ref: Element.Ref, effect: Schema.Literals(['pressed', 'selected', 'focused']) })),
    evidence: Schema.optionalKey(Schema.Struct({ ref: Schema.optionalKey(Element.Ref), change: Schema.Literals(['value', 'selection', 'title', 'expanded', 'focused', 'opened', 'closed', 'window', 'drawn']) })),
    openedContainer: Schema.optionalKey(Element.Ref),
    restored: Schema.optionalKey(ApplicationFailure.Stated),
});
const Pasteboard = Schema.Struct({
    locator: Element.Locator,
    types: Schema.Array(Schema.String),
    accessBehavior: Schema.Union([Schema.Literals(['default', 'ask', 'alwaysAllow', 'alwaysDeny']), Schema.Int]),
    detectedPatterns: Default.list(Schema.String),
    contentType: Schema.optionalKey(Schema.String),
    content: Schema.optionalKey(Schema.TaggedUnion({ text: { value: Schema.String }, withheld: {}, concealed: {} })),
});
const LogEntry = Schema.Struct({
    date: Schema.DateTimeUtcFromString,
    level: Schema.optionalKey(Schema.Literals(['debug', 'info', 'notice', 'error', 'fault'])),
    processIdentifier: Schema.Int,
    process: Schema.String,
    sender: Schema.String,
    subsystem: Schema.String,
    category: Schema.String,
    composedMessage: Schema.String,
});
const Fields = Schema.Record(Schema.String, Schema.Finite);
const SystemLoad = Schema.Struct({ vmStatistics: Fields, swapUsage: Fields, memoryFreePercentage: Schema.Int, loadAverage: Schema.Array(Schema.Finite) });
const Written = ApplicationFailure.read(Schema.Array(Schema.URL));
const Action = {
    Route,
    Step,
    Timing,
    Input: input(Sample),
    Pasteboard,
    LogEntry,
    Written,
    Record: Schema.Struct({ ...Struct.pick(Capture.fields, ['source', 'longestSide']), ...Struct.pick(Capture.fields.mode.cases.recording.fields, ['keyFrameLimit']) }),
    Outcome: Schema.Struct({
        outcomes: Schema.Array(ApplicationFailure.read(StepOutcome)),
        state: Instance.State,
        diagnosis: Schema.optionalKey(
            Schema.Struct({
                usage: Instance.State.cases.running.fields.usage.schema,
                powerAssertions: Instance.fields.powerAssertions.schema,
                load: ApplicationFailure.read(Schema.Struct({ processorIdle: Schema.optionalKey(Schema.Finite), processorsIdle: Schema.Finite.pipe(Schema.NullOr, Schema.Array), vmStatistics: Fields, end: SystemLoad })),
                faults: ApplicationFailure.read(Schema.Array(Schema.Struct(Struct.pick(LogEntry.fields, ['level', 'subsystem', 'category', 'composedMessage'])))),
            }),
        ),
        written: Schema.optionalKey(Written),
        pasteboard: Schema.optionalKey(ApplicationFailure.read(Pasteboard)),
        frames: Schema.optionalKey(Capture.Frame.pipe(Schema.Array, ApplicationFailure.read)),
        released: Default.list(ApplicationFailure.Stated),
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Action };
