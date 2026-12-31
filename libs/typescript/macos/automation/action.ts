import { Duration, Effect, Number, Predicate, Schema, SchemaTransformation, Struct } from 'effect';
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

interface PointerFields extends Pick<Schema.Struct.Type<typeof pacing>, 'count' | 'edge'> {
    readonly pointer?: unknown;
    readonly path?: readonly unknown[];
    readonly button?: unknown;
    readonly by?: readonly [horizontal: number, vertical: number];
    readonly unit?: 'pixel' | 'line';
}

// --- [INPUT]

const Milliseconds = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: Duration.toMillis(MAX_STEP_DURATION) })).pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.durationFromMillis));
const Pressure = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const Tilt = Schema.Finite.check(Schema.isBetween({ minimum: -1, maximum: 1 }));
const Pen = [Schema.Tuple([Schema.Finite, Schema.Finite, Pressure]), Schema.Tuple([Schema.Finite, Schema.Finite, Pressure, Tilt, Tilt])] as const;
const Sample = Schema.Union([InterfaceElement.Point, ...Pen]);
const isPen = Schema.is(Schema.Union(Pen));
const isSample = Schema.is(Sample);
const pacingChecks = [
    Schema.makeFilter(({ hold = Duration.zero, count = 1, every = Duration.zero }: Schema.Struct.Type<typeof pacing>) => every.pipe(Duration.times(count - 1), Duration.sum(hold), Duration.isLessThanOrEqualTo(MAX_STEP_DURATION)), { expected: `run within ${Duration.format(MAX_STEP_DURATION)}` }),
    Schema.makeFilter(({ every, jitter = Duration.zero }: Schema.Struct.Type<typeof pacing>) => every !== undefined || Duration.isZero(jitter), { expected: 'jitter only with every' }),
    Schema.makeFilter(({ hold = Duration.zero, every = Duration.infinity, jitter = Duration.zero }: Schema.Struct.Type<typeof pacing>) => Duration.isGreaterThanOrEqualTo(every, Duration.sum(hold, jitter)), { expected: 'every at least hold plus jitter' }),
] as const;
const pointerChecks = [
    Schema.makeFilter(({ pointer, path = [] }: PointerFields) => [pointer, ...path].filter(isSample).every(([x, y]) => Math.abs(x) <= MAX_COORDINATE && Math.abs(y) <= MAX_COORDINATE), { expected: 'coordinates within 32 bits' }),
    Schema.makeFilter(
        ({ by: [horizontal, vertical] = [1, 1], count = 1, edge, unit = 'pixel' }: PointerFields) => {
            const isLift = horizontal === 0 && vertical === 0 && edge === 'up' && unit === 'pixel' && count === 1;
            return isLift || Number.between(Math.round(Math.max(Math.abs(horizontal), Math.abs(vertical))), { minimum: 1, maximum: MAX_COORDINATE - 1 });
        },
        { expected: 'by of 1 or more, within 32 bits, or [0, 0] to lift one pixel scroll' },
    ),
    Schema.makeFilter(({ path = [], by, count = 1 }: PointerFields) => path.length === 0 || (by === undefined && count === 1), { expected: 'path without by or count' }),
    Schema.makeFilter(({ pointer, path = [], button = 'left', by }: PointerFields) => ([pointer, ...path].every(isPen) ? by === undefined && button === 'left' : ![pointer, ...path].some(isPen)), { expected: 'pen data on every point of a left press without by' }),
] as const;
const modifiers = Schema.Array(Shortcut.Modifier).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([])));
const pacing = {
    hold: Schema.optionalKey(Milliseconds),
    count: Schema.optionalKey(Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: Duration.toMillis(MAX_STEP_DURATION) }))),
    every: Schema.optionalKey(Milliseconds),
    jitter: Schema.optionalKey(Milliseconds),
    edge: Schema.optionalKey(Schema.Literals(['down', 'up'])),
};
const pointerInput = <Position extends Schema.Top>(position: Position) =>
    Schema.Struct({
        pointer: position,
        path: position.pipe(Schema.Array, Schema.optionalKey),
        button: Schema.optionalKey(Schema.Union([Schema.Literals(['left', 'right', 'middle', 'none']), Schema.Int.check(Schema.isBetween({ minimum: 3, maximum: 31 }))])),
        by: Schema.optionalKey(Schema.Tuple([Schema.Finite, Schema.Finite])),
        unit: Schema.optionalKey(Schema.Literals(['pixel', 'line'])),
        modifiers,
        ...pacing,
    }).check(...pointerChecks, ...pacingChecks);

// --- [STEPS]

const Route = Schema.TaggedUnion({ source: { member: Schema.String, approximated: Schema.Array(Schema.String) }, accessibility: {}, ...Struct.Record(['window', 'focused'], { number: InterfaceElement.WindowNumber }) });
const RouteKind = Schema.Literals(Struct.keys(Route.cases));
const from = Schema.optionalKey(Schema.Literals(Struct.keys(Struct.omit(Route.cases, ['source']))));
const copiedFields = { text: { value: Schema.String }, styled: { value: Schema.String, html: Schema.String }, files: { urls: Schema.NonEmptyArray(Schema.URL) }, image: { data: Schema.Uint8Array } };
const Copied = Schema.TaggedUnion(copiedFields);
const isPhysical = Schema.is(Shortcut.PhysicalKeyCode);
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
    pointerInput(Schema.Union([InterfaceQuery.Target, Sample])).mapFields((fields) => ({ _tag: Schema.tag('pointer'), ...fields, windows: InterfaceElement.WindowNumber.pipe(Schema.Array, Schema.optionalKey), from }), { unsafePreserveChecks: true }),
    Schema.TaggedStruct('press', { at: InterfaceQuery.Target, action: Schema.optionalKey(Schema.String), to: Schema.optionalKey(Schema.Union([InterfaceElement.Scalar, Copied])), range: Schema.optionalKey(Schema.Union([InterfaceElement.TextRange, Schema.String])), from }).check(
        Schema.makeFilter(({ to, range }) => range === undefined || to === undefined || Predicate.isString(to), { expected: 'to as text beside range' }),
    ),
    Schema.TaggedStruct('hold', { modifiers: Schema.NonEmptyArray(Shortcut.Modifier), hold: Milliseconds }),
]).pipe(Schema.toTaggedUnion('_tag'));

// --- [OUTCOMES]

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
    evidence: Schema.optionalKey(Schema.Struct({ ref: Schema.optionalKey(Schema.Int), change: Schema.Literals(['value', 'selection', 'title', 'expanded', 'focused', 'opened', 'closed', 'window', 'drawn']) })),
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
        record: Schema.optionalKey(Schema.Struct({ ...Struct.pick(Capture.fields, ['source', 'longestSide']), ...Struct.pick(Capture.fields.mode.cases.recording.fields, ['keyFrameLimit', 'movie']) })),
        observe: Schema.Literals(['diagnostics', 'files', 'foreground', 'pixels', 'pasteboard', 'pasteboardText']).pipe(Schema.Array, Schema.optionalKey),
        through: from,
        batch: Schema.optionalKey(Schema.Literals(['sequential', 'independent'])),
    }),
) {
    static readonly PointerInput = pointerInput(Sample);
    static readonly LogEntry = LogEntry;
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
    static readonly Pasteboard = Pasteboard;
    static readonly Copied = Copied;
    static readonly Route = Route;
    static readonly RouteKind = RouteKind;
    static readonly Step = Step;
    static readonly StepOutcome = StepOutcome;
    static readonly WrittenFiles = WrittenFiles;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isCharacter = Schema.is(Shortcut.Character);
const isCommanding = Schema.is(Shortcut.Modifier.pick(['command', 'control']));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Action };
