import { Duration, Effect, Match, Number, Predicate, Schema, SchemaTransformation, Struct } from 'effect';
import { Instance } from '#/application/instance';
import { Capture } from '#/capture';
import { AutomationError } from '#/errors';
import { InterfaceElement } from '#/interface/element';
import { InterfaceQuery } from '#/interface/query';
import { Shortcut } from '#/interface/shortcut';
import { omitDefault } from '#/omit-default';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_COORDINATE = 2_147_483_647;
const MAX_STEP_DURATION = Duration.minutes(2);

// --- [TYPES] ---------------------------------------------------------------------------

const Milliseconds = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: Duration.toMillis(MAX_STEP_DURATION) })).pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.durationFromMillis));
const Pressure = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const Tilt = Schema.Finite.check(Schema.isBetween({ minimum: -1, maximum: 1 }));
const Stylus = Schema.Struct({
    pointingDevice: Schema.optionalKey(Schema.Literals(['unknown', 'pen', 'cursor', 'eraser'])),
    ...Struct.Record(['deviceID', 'pointingDeviceID', 'tabletID', 'systemTabletID', 'vendorID', 'vendorPointingDeviceType', 'pointingDeviceSerialNumber', 'uniqueID'], Schema.optionalKey(Schema.Int)),
});

const PointSample = Schema.Struct({
    at: InterfaceElement.Point,
    pressure: Schema.optionalKey(Pressure),
    tilt: Schema.optionalKey(Schema.Tuple([Tilt, Tilt])),
    rotation: Schema.optionalKey(Schema.Finite),
    tangentialPressure: Schema.optionalKey(Tilt),
    absoluteZ: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: -MAX_COORDINATE - 1.5, maximum: MAX_COORDINATE + 0.5, exclusiveMinimum: true, exclusiveMaximum: true }))),
});

const Sample = Schema.Union([InterfaceElement.Point, Schema.Tuple([Schema.Finite, Schema.Finite, Pressure]), Schema.Tuple([Schema.Finite, Schema.Finite, Pressure, Tilt, Tilt]), PointSample]).pipe(
    Schema.decodeTo(
        PointSample,
        SchemaTransformation.transform({
            decode: (sample) => ('length' in sample ? { at: [sample[0], sample[1]] as const, ...(sample.length !== 2 && { pressure: sample[2] }), ...(sample.length === 5 && { tilt: [sample[3], sample[4]] as const }) } : sample),
            encode: (sample) => {
                const { at, pressure, tilt, ...metrics } = sample;
                return Match.value([Struct.keys(metrics).length, pressure, tilt]).pipe(
                    Match.when([0, Match.undefined, Match.undefined], () => at),
                    Match.when([0, Match.number, Match.undefined], ([, level]) => [...at, level] as const),
                    Match.when([0, Match.number, Match.defined], ([, level, axes]) => [...at, level, ...axes] as const),
                    Match.orElse(() => sample),
                );
            },
        }),
    ),
);

const modifiers = Schema.Array(Shortcut.Modifier).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([])));

const pacing = {
    hold: Schema.optionalKey(Milliseconds),
    count: Schema.optionalKey(Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: Duration.toMillis(MAX_STEP_DURATION) }))),
    every: Schema.optionalKey(Milliseconds),
    jitter: Schema.optionalKey(Milliseconds),
    edge: Schema.optionalKey(Schema.Literals(['down', 'up'])),
};

const pacingChecks = [
    Schema.makeFilter(({ hold = Duration.zero, count = 1, every = Duration.zero }: Schema.Struct.Type<typeof pacing>) => every.pipe(Duration.times(count - 1), Duration.sum(hold), Duration.isLessThanOrEqualTo(MAX_STEP_DURATION)), { expected: `run within ${Duration.format(MAX_STEP_DURATION)}` }),
    Schema.makeFilter(({ every, jitter = Duration.zero }: Schema.Struct.Type<typeof pacing>) => every !== undefined || Duration.isZero(jitter), { expected: 'jitter only with every' }),
    Schema.makeFilter(({ hold = Duration.zero, every = Duration.infinity, jitter = Duration.zero }: Schema.Struct.Type<typeof pacing>) => Duration.isGreaterThanOrEqualTo(every, Duration.sum(hold, jitter)), { expected: 'every at least hold plus jitter' }),
] as const;

const pointerInput = <Position extends Schema.Top>(position: Position) =>
    Schema.Struct({
        pointer: position,
        path: position.pipe(Schema.Array, Schema.optionalKey),
        stylus: Schema.optionalKey(Stylus),
        button: Schema.optionalKey(Schema.Union([Schema.Literals(['left', 'right', 'middle', 'none']), Schema.Int.check(Schema.isBetween({ minimum: 3, maximum: 31 }))])),
        by: Schema.optionalKey(Schema.Union([InterfaceElement.Point, Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite])])),
        unit: Schema.optionalKey(Schema.Literals(['pixel', 'line'])),
        modifiers,
        ...pacing,
    });

const Pointer = pointerInput(Schema.Union([InterfaceQuery.Target, Sample]));
const pointerChecks = [
    Schema.makeFilter(({ pointer, path = [] }: typeof Pointer.Type) => [pointer, ...path].filter(isSample).every(({ at }) => at.every((axis) => Math.abs(axis) <= MAX_COORDINATE)), { expected: 'coordinates within 32 bits' }),
    Schema.makeFilter(
        ({ by, count = 1, edge, unit = 'pixel' }: typeof Pointer.Type) => {
            const travel = by?.reduce((maximum, axis) => Number.max(maximum, Math.abs(axis)), 0);
            return travel === undefined || (travel === 0 && edge === 'up' && unit === 'pixel' && count === 1) || Number.between(Math.round(travel), { minimum: 1, maximum: MAX_COORDINATE - 1 });
        },
        { expected: 'by of 1 or more, within 32 bits, or all zeros to lift one pixel scroll' },
    ),
    Schema.makeFilter(({ path = [], by }: typeof Pointer.Type) => path.length === 0 || by === undefined, { expected: 'path without by' }),
    Schema.makeFilter(({ pointer, path = [], by }: typeof Pointer.Type) => (isPen(pointer) ? by === undefined && path.every(isPen) : !path.some(isPen)), { expected: 'pen data on every point without by' }),
    ...pacingChecks,
] as const;

const Route = Schema.TaggedUnion({ source: { member: Schema.String, approximated: Schema.Array(Schema.String) }, accessibility: {}, ...Struct.Record(['window', 'focused'], { number: InterfaceElement.WindowNumber }) });
const RouteKind = Schema.Literals(Struct.keys(Route.cases));
const from = Schema.optionalKey(Schema.Literals(Struct.keys(Struct.omit(Route.cases, ['source']))));
const copiedFields = { text: { value: Schema.String }, styled: { value: Schema.String, html: Schema.String }, files: { urls: Schema.NonEmptyArray(Schema.URL) }, image: { data: Schema.Uint8Array } };
const Copied = Schema.TaggedUnion(copiedFields);
const Key = Shortcut.fields.key.check(Schema.makeFilter((key) => Predicate.isString(key) || isPhysical(key), { expected: 'a character, key name or physical key code' }));
const keyFields = { key: Schema.optionalKey(Key), text: Schema.optionalKey(Schema.NonEmptyString), modifiers, at: Schema.optionalKey(InterfaceQuery.Target), ...pacing, from };

const Step = Schema.Union([
    Schema.TaggedStruct('key', keyFields).check(
        ...pacingChecks,
        Schema.makeFilter(({ key, text }: Schema.Struct.Type<typeof keyFields>) => (key === undefined) !== (text === undefined), { expected: 'key or text' }),
        Schema.makeFilter(({ text, modifiers: stepModifiers, hold = Duration.zero, edge }: Schema.Struct.Type<typeof keyFields>) => text === undefined || isCharacter(text) || (Duration.isZero(hold) && edge === undefined && !stepModifiers.some(isCommanding)), {
            expected: 'multi-character text without hold, edge, command, or control',
        }),
    ),
    Pointer.mapFields((fields) => ({ _tag: Schema.tag('pointer'), ...fields, windows: InterfaceElement.WindowNumber.pipe(Schema.Array, Schema.optionalKey), from })).check(...pointerChecks),
    Schema.TaggedStruct('press', { at: InterfaceQuery.Target, action: Schema.optionalKey(Schema.String), to: Schema.optionalKey(Schema.Union([InterfaceElement.Scalar, Copied])), range: Schema.optionalKey(Schema.Union([InterfaceElement.TextRange, Schema.String])), from }).check(
        Schema.makeFilter(({ to, range }) => range === undefined || to === undefined || Predicate.isString(to), { expected: 'to as text beside range' }),
    ),
    Schema.TaggedStruct('hold', { modifiers: Schema.NonEmptyArray(Shortcut.Modifier), hold: Milliseconds }),
]).pipe(Schema.toTaggedUnion('_tag'));

const StepOutcome = Schema.Struct({
    proof: Schema.Literals(['accepted', 'change', 'value', 'scrollLimit', 'delivered', 'posted', 'unanswered', 'exit', 'unchanged', 'skipped']).annotate({
        description: 'Accepted records action acknowledgement. Delivered records process receipt. Posted records the send. Change and value report observed results. Unanswered means the expected result could not be established.',
    }),
    frame: Schema.optionalKey(InterfaceElement.Frame),
    route: Schema.optionalKey(Route),
    inputDelivery: Schema.optionalKey(
        Schema.Struct({ posted: Schema.Natural, processReceipt: Schema.Boolean, receivedEvent: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))).annotate({ description: 'Highest observed event number in the input sequence, starting at one.' }), uncertain: Schema.Boolean }).annotate({
            description: 'Posted event count, receipt of the final event and remaining uncertainty, independent of the observed result.',
        }),
    ),
    pasteboardPreparation: Schema.optionalKey(Schema.Int),
    tried: omitDefault(Schema.Array(Schema.Struct({ route: RouteKind, failure: AutomationError.Json })), []),
    observationFailure: Schema.optionalKey(AutomationError.Json),
    activation: Schema.optionalKey(Instance.ActivationState),
    popUps: omitDefault(Schema.Array(Schema.Struct({ window: InterfaceElement.WindowNumber, closed: Schema.Boolean })), []),
    scrolled: Schema.optionalKey(Schema.Struct({ horizontal: Schema.optionalKey(Schema.Finite), vertical: Schema.optionalKey(Schema.Finite), rows: Schema.optionalKey(Schema.Int), showing: Schema.Array(Schema.Struct({ index: Schema.Int, label: Schema.optionalKey(Schema.String) })) })),
    resolved: Schema.optionalKey(Schema.Struct({ ref: InterfaceElement.Ref, effect: Schema.Literals(['pressed', 'selected', 'focused']) })),
    evidence: Schema.optionalKey(Schema.Struct({ ref: Schema.optionalKey(InterfaceElement.Ref), change: Schema.Literals(['value', 'selection', 'title', 'expanded', 'focused', 'opened', 'closed', 'window', 'drawn']) })),
    openedContainer: Schema.optionalKey(InterfaceElement.Ref),
    restored: Schema.optionalKey(AutomationError.Json),
    blockedBy: Schema.optionalKey(Schema.Natural),
    disturbed: omitDefault(Schema.Array(Schema.Struct({ invariant: Schema.Literals(['pointer', 'front', 'keyFocus', 'keyWindow', 'windowOrder', 'windowFrame']), repaired: Schema.Boolean })), []),
});

const Pasteboard = Schema.Struct({
    locator: InterfaceElement.Locator,
    types: Schema.Array(Schema.String),
    accessBehavior: Schema.Union([Schema.Literals(['default', 'ask', 'alwaysAllow', 'alwaysDeny']), Schema.Int]),
    detectedPatterns: omitDefault(Schema.Array(Schema.String), []),
    contentType: Schema.optionalKey(Schema.String),
    content: Schema.optionalKey(Schema.TaggedUnion({ ...copiedFields, withheld: {}, concealed: {} })),
});

const LogEntry = Schema.Struct({ date: Schema.DateTimeUtcFromString, level: Schema.optionalKey(Schema.Literals(['debug', 'info', 'notice', 'error', 'fault'])), processIdentifier: Schema.Int, ...Struct.Record(['process', 'sender', 'subsystem', 'category', 'composedMessage'], Schema.String) });
const statistics = Schema.Record(Schema.String, Schema.Finite);
const WrittenFiles = AutomationError.Result(Schema.Array(Schema.URL));

class Action extends Schema.Opaque<Action>()(
    Schema.Struct({
        instance: Instance.fields.instance,
        steps: Schema.NonEmptyArray(Step),
        record: Schema.optionalKey(Schema.Struct({ ...Struct.omit(Capture.fields, ['mode']), ...Struct.omit(Capture.fields.mode.cases.recording.fields, ['_tag', 'duration']) })),
        observe: Schema.Literals(['diagnostics', 'files', 'foreground', 'pixels', 'pasteboard', 'pasteboardText']).pipe(Schema.Array, Schema.optionalKey),
        through: from,
        batch: Schema.optionalKey(Schema.Literals(['sequential', 'independent'])),
    }),
) {
    static readonly PointerInput = pointerInput(Sample).check(...pointerChecks);
    static readonly LogEntry = LogEntry;
    static readonly Pasteboard = Pasteboard;
    static readonly Copied = Copied;
    static readonly Route = Route;
    static readonly RouteKind = RouteKind;
    static readonly Step = Step;
    static readonly StepOutcome = StepOutcome;
    static readonly WrittenFiles = WrittenFiles;

    static readonly Outcome = Schema.Struct({
        outcomes: Schema.Array(AutomationError.Result(StepOutcome)),
        state: Instance.State,
        diagnosis: Schema.optionalKey(
            Schema.Struct({
                usage: Instance.State.cases.running.fields.usage.schema,
                powerAssertions: Instance.fields.powerAssertions.schema,
                load: AutomationError.Result(
                    Schema.Struct({
                        processorIdle: Schema.optionalKey(Schema.Finite),
                        processorsIdle: Schema.Finite.pipe(Schema.NullOr, Schema.Array),
                        vmStatistics: statistics,
                        end: Schema.Struct({ vmStatistics: statistics, swapUsage: statistics, memoryFreePercentage: AutomationError.Result(Schema.Int), loadAverage: Schema.Array(Schema.Finite) }),
                    }),
                ),
                faults: Schema.Array(LogEntry).pipe(AutomationError.Result),
            }),
        ),
        written: Schema.optionalKey(WrittenFiles),
        pasteboard: Schema.optionalKey(AutomationError.Result(Pasteboard)),
        pasteboardChange: Schema.optionalKey(Schema.Struct({ before: Schema.Int, after: Schema.Int, attribution: Schema.Literal('unknown') })),
        frames: Schema.optionalKey(Capture.Image.pipe(Schema.Array, AutomationError.Result)),
        released: Schema.Array(AutomationError.Json).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isCharacter = Schema.is(Shortcut.Character);
const isCommanding = Schema.is(Shortcut.Modifier.pick(['command', 'control']));
const isPhysical = Schema.is(Shortcut.PhysicalKeyCode);
const isSample = Schema.is(PointSample);
const isPen = (sample: unknown) => isSample(sample) && Struct.keys(sample).some((key) => key !== 'at');

// --- [EXPORTS] -------------------------------------------------------------------------

export { Action };
