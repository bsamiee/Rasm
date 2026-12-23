import { Duration, Effect, Predicate, Schema, SchemaTransformation, Struct } from 'effect';
import { Instance } from '#/application/instance';
import { Capture } from '#/capture';
import { AutomationError } from '#/errors';
import { Element } from '#/interface/element';
import { InterfaceQuery } from '#/interface/query';
import { omitDefault } from '#/omit-default';

// --- [VALUES] --------------------------------------------------------------------------

const PLANE = 2_147_483_647;
const DEADLINE = Duration.minutes(2);

// --- [TYPES] ---------------------------------------------------------------------------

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
const modifiers = Schema.Array(Element.Modifier).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([])));
const Target = Schema.Union([Element.Ref, InterfaceQuery.Reference]);
const Timing = { hold: Schema.optionalKey(Span), count: Schema.optionalKey(Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: Duration.toMillis(DEADLINE) }))), every: Schema.optionalKey(Span), jitter: Schema.optionalKey(Span), edge: Schema.optionalKey(Schema.Literals(['down', 'up'])) };
const input = <Position extends Schema.Top>(position: Position) =>
    Schema.Struct({
        pointer: position,
        path: position.pipe(Schema.Array, Schema.optionalKey),
        button: Schema.optionalKey(Schema.Literals(['left', 'right', 'middle', 'none'])),
        by: Schema.optionalKey(Schema.Tuple([Schema.Finite, Schema.Finite])),
        unit: Schema.optionalKey(Schema.Literals(['pixel', 'line'])),
        modifiers,
        ...Timing,
    }).check(pointed, paced);
const Kind = Schema.Literals(['source', 'accessibility', 'window', 'focused']);
const Route = Object.assign(Schema.TaggedUnion({ source: { member: Schema.String, approximated: Schema.Array(Schema.String) }, window: { number: Element.WindowNumber }, focused: { number: Element.WindowNumber } }), { Kind });
const NativeRoute = Schema.optionalKey(Kind.pick(['accessibility', 'window', 'focused']));

class StepOutcome extends Schema.Opaque<StepOutcome>()(
    Schema.Struct({
        proof: Schema.Literals(['accepted', 'change', 'value', 'scrollLimit', 'delivered', 'posted', 'unanswered', 'exit', 'unchanged', 'skipped']).annotate({
            description: 'Accepted records action acknowledgement. Delivered records process receipt. Posted records the send. Change and value report observed results. Unanswered means the expected result could not be established.',
        }),
        frame: Schema.optionalKey(Element.Frame),
        route: Schema.optionalKey(Route),
        inputDelivery: Schema.optionalKey(Schema.Struct({ posted: Schema.Natural, processReceipt: Schema.Boolean }).annotate({ description: 'Posted event count and receipt from the target process, independent of the observed result.' })),
        tried: omitDefault.list(Schema.Struct({ route: Kind, failure: AutomationError.Stated })),
        activation: Schema.optionalKey(Instance.ActivationState),
        popUps: omitDefault.list(Schema.Struct({ window: Element.WindowNumber, closed: Schema.Boolean })),
        scrolled: Schema.optionalKey(Schema.Struct({ horizontal: Schema.optionalKey(Schema.Finite), vertical: Schema.optionalKey(Schema.Finite), rows: Schema.optionalKey(Schema.Int), showing: Schema.Array(Schema.Struct({ index: Schema.Int, label: Schema.optionalKey(Schema.String) })) })),
        resolved: Schema.optionalKey(Schema.Struct({ ref: Element.Ref, effect: Schema.Literals(['pressed', 'selected', 'focused']) })),
        evidence: Schema.optionalKey(Schema.Struct({ ref: Schema.optionalKey(Schema.Int), change: Schema.Literals(['value', 'selection', 'title', 'expanded', 'focused', 'opened', 'closed', 'window', 'drawn']) })),
        openedContainer: Schema.optionalKey(Element.Ref),
        restored: Schema.optionalKey(AutomationError.Stated),
        blockedBy: Schema.optionalKey(Schema.Natural),
        disturbed: omitDefault.list(Schema.Struct({ invariant: Schema.Literals(['pointer', 'front', 'keyFocus', 'keyWindow', 'windowOrder', 'windowFrame']), repaired: Schema.Boolean })),
    }),
) {}
class Pasteboard extends Schema.Opaque<Pasteboard>()(
    Schema.Struct({
        locator: Element.Locator,
        types: Schema.Array(Schema.String),
        accessBehavior: Schema.Union([Schema.Literals(['default', 'ask', 'alwaysAllow', 'alwaysDeny']), Schema.Int]),
        detectedPatterns: omitDefault.list(Schema.String),
        contentType: Schema.optionalKey(Schema.String),
        content: Schema.optionalKey(Schema.TaggedUnion({ text: { value: Schema.String }, withheld: {}, concealed: {} })),
    }),
) {}
class LogEntry extends Schema.Opaque<LogEntry>()(
    Schema.Struct({ date: Schema.DateTimeUtcFromString, level: Schema.optionalKey(Schema.Literals(['debug', 'info', 'notice', 'error', 'fault'])), processIdentifier: Schema.Int, process: Schema.String, sender: Schema.String, subsystem: Schema.String, category: Schema.String, composedMessage: Schema.String }),
) {}
const Fields = Schema.Record(Schema.String, Schema.Finite);
class SystemLoad extends Schema.Opaque<SystemLoad>()(Schema.Struct({ vmStatistics: Fields, swapUsage: Fields, memoryFreePercentage: Schema.Int, loadAverage: Schema.Array(Schema.Finite) })) {}
class Load extends Schema.Opaque<Load>()(Schema.Struct({ processorIdle: Schema.optionalKey(Schema.Finite), processorsIdle: Schema.Finite.pipe(Schema.NullOr, Schema.Array), vmStatistics: Fields, end: SystemLoad })) {}
class Diagnosis extends Schema.Opaque<Diagnosis>()(Schema.Struct({ usage: AutomationError.Result(Instance.UsageInterval), powerAssertions: Instance.fields.powerAssertions.schema, load: AutomationError.Result(Load), faults: Schema.Array(LogEntry).pipe(AutomationError.Result) })) {}
const Written = AutomationError.Result(Schema.Array(Schema.URL));
class PointerInput extends Schema.Opaque<PointerInput>()(Sample.pipe(input)) {}
class Recording extends Schema.Opaque<Recording>()(Schema.Struct({ ...Struct.pick(Capture.fields, ['source', 'longestSide']), ...Struct.pick(Capture.fields.mode.cases.recording.fields, ['keyFrameLimit']) })) {}

const Action = {
    Route,
    Target,
    Policy: Schema.Struct({ observe: Schema.Literals(['diagnostics', 'files', 'foreground', 'pixels', 'pasteboard', 'pasteboardText']).pipe(Schema.Array, Schema.optionalKey), through: NativeRoute, batch: Schema.optionalKey(Schema.Literals(['sequential', 'independent'])) }),
    Step: Schema.Union([
        Schema.TaggedStruct('key', { key: Schema.optionalKey(Element.Shortcut.fields.key), text: Schema.optionalKey(Schema.NonEmptyString), modifiers, at: Schema.optionalKey(Target), ...Timing, from: NativeRoute }).check(
            paced,
            Schema.makeFilter(
                ({ key, text, modifiers: held = [], hold = Duration.zero, edge }: { readonly key?: unknown; readonly text?: string; readonly modifiers?: readonly (typeof Element.Modifier.Type)[]; readonly hold?: Duration.Duration; readonly edge?: string }) =>
                    (key !== undefined) !== (text !== undefined) && (text === undefined || Element.isSingleGrapheme(text) || (Duration.isZero(hold) && edge === undefined && !held.some((modifier) => modifier === 'command' || modifier === 'control'))),
                { expected: 'key or text; multi-character text cannot use hold, edge, command, or control' },
            ),
        ),
        input(Schema.Union([Target, Sample])).mapFields((fields) => ({ _tag: Schema.tag('pointer'), ...fields, windows: Element.WindowNumber.pipe(Schema.Array, Schema.optionalKey), from: NativeRoute }), { unsafePreserveChecks: true }),
        Schema.TaggedStruct('press', { at: Target, action: Schema.optionalKey(Schema.String), to: Schema.optionalKey(Schema.Union([Element.Value, Element.Frame])), range: Schema.optionalKey(Schema.Union([Element.TextRange, Schema.String])), from: NativeRoute }).check(
            Schema.makeFilter(({ action, to, range }) => action !== 'AXRaise' && (range === undefined || to === undefined || Predicate.isString(to)), { expected: 'action other than AXRaise, and to as text beside range' }),
        ),
        Schema.TaggedStruct('hold', { modifiers: Schema.NonEmptyArray(Element.Modifier), hold: Span }),
    ]).pipe(Schema.toTaggedUnion('_tag')),
    StepOutcome,
    Timing,
    PointerInput,
    Pasteboard,
    LogEntry,
    SystemLoad,
    Load,
    Diagnosis,
    Written,
    Recording,
    Outcome: Schema.Struct({
        outcomes: Schema.Array(AutomationError.Result(StepOutcome)),
        state: Instance.State,
        diagnosis: Schema.optionalKey(Diagnosis),
        written: Schema.optionalKey(Written),
        pasteboard: Schema.optionalKey(AutomationError.Result(Pasteboard)),
        pasteboardChange: Schema.optionalKey(Schema.Struct({ before: Schema.Int, after: Schema.Int, attribution: Schema.Literal('unknown') })),
        frames: Schema.optionalKey(Capture.Frame.pipe(Schema.Array, AutomationError.Result)),
        released: omitDefault.list(AutomationError.Stated),
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Action };
