import { Function, Record, Schema, Struct } from 'effect';
import { Element } from '#/element';
import { ApplicationFailure } from '#/failure';

// --- [TYPES] ---------------------------------------------------------------------------

interface WatchedInstance extends Instance {
    readonly language: string;
}

// --- [MODELS] --------------------------------------------------------------------------

const spent = { cpu: Schema.DurationFromMillis, runnable: Schema.DurationFromMillis, pageWait: Schema.DurationFromMillis, diskBytesRead: Schema.Finite, diskBytesWritten: Schema.Finite };
class ProcessUsage extends Schema.Opaque<ProcessUsage>()(Schema.Struct({ ...spent, footprint: Schema.Finite, powerAssertions: Schema.String.pipe(Schema.Array, ApplicationFailure.read) })) {}
class UsageInterval extends Schema.Opaque<UsageInterval>()(Schema.Struct({ cause: Schema.Literals(['running', 'runnable', 'paging', 'reading', 'writing', 'idle']), duration: Schema.DurationFromMillis, ...spent, end: ProcessUsage })) {}
class DiagnosticReport extends Schema.Opaque<DiagnosticReport>()(
    Schema.Struct({
        url: Schema.URLFromString,
        kind: Schema.Literals(['crash', 'hang', 'diag', 'spin']),
        date: Schema.DateTimeUtcFromString,
        event: Schema.optionalKey(Schema.String),
        exception: Schema.optionalKey(Schema.Struct({ type: Schema.String, signal: Schema.optionalKey(Schema.String), subtype: Schema.optionalKey(Schema.String), message: Schema.optionalKey(Schema.String), rawCodes: Schema.Finite.pipe(Schema.Array, Schema.optionalKey) })),
        termination: Schema.optionalKey(
            Schema.Struct({
                namespace: Schema.String,
                code: Schema.optionalKey(Schema.Finite),
                indicator: Schema.optionalKey(Schema.String),
                byProc: Schema.optionalKey(Schema.String),
                reasons: Schema.String.pipe(Schema.Array, Schema.optionalKey),
                details: Schema.String.pipe(Schema.Array, Schema.optionalKey),
            }),
        ),
    }),
) {}
class WindowSummary extends Schema.Opaque<WindowSummary>()(
    Schema.Struct({
        number: Element.WindowNumber,
        title: Schema.optionalKey(Schema.String),
        frame: Element.Frame,
        onScreen: Schema.Boolean,
        hidden: Schema.Boolean,
        container: Schema.optionalKey(Element.Ref),
        kind: Schema.optionalKey(Element.cases.container.fields.kind),
        document: Schema.optionalKey(Schema.String),
        prompting: Schema.Boolean,
        presented: Schema.Boolean,
    }),
) {}
const ended = {
    detail: Schema.Literals(['memory', 'codeSigning', 'decryption']).pipe(Schema.Array, Schema.optionalKey),
    reportPending: Schema.optionalKey(Schema.Boolean),
    report: Schema.optionalKey(ApplicationFailure.read(DiagnosticReport)),
};
const Termination = Schema.TaggedUnion({ status: { status: Schema.Int, ...ended }, signal: { signal: Schema.Int, ...ended }, unread: { failure: ApplicationFailure.Stated, ...ended } });
const Status = Schema.TaggedUnion({ launching: {}, responding: {}, unresponsive: { thread: Schema.Literals(['running', 'runnable', 'throttled', 'uninterruptible', 'sleeping', 'stopped', 'traced']) } });
const facts = (status: typeof Status.Type): readonly string[] => Status.matchOrElse(status, { unresponsive: ({ thread }) => [`main thread ${thread}`] }, () => []);
const State = Object.assign(
    Schema.TaggedUnion({
        running: {
            active: Schema.Boolean,
            status: Status,
            usage: Schema.optionalKey(ApplicationFailure.read(UsageInterval)),
            windows: Schema.Array(WindowSummary),
            statusItems: Schema.optionalKey(ApplicationFailure.read(Schema.Natural)),
        },
        failed: { failure: ApplicationFailure.Stated },
        exited: { termination: Termination },
    }),
    { Status: Object.assign(Status, { facts }), Termination },
);
const ActivationState = Schema.TaggedUnion({ background: {}, foreground: {}, restored: { back: Schema.Boolean } });
const QuitMode = Schema.Literals(['asking', 'saving', 'discarding', 'forcing']);
const ObservationMode = Schema.Literals(['passive', 'active']);
class Instance extends Schema.Class<Instance, { readonly brand: unique symbol }>('Instance')({
    instance: Schema.String.check(Schema.isPattern(/^\d+@\d+$/u)).pipe(Schema.brand('ProcessInstance')),
    identifier: Schema.String,
    name: Schema.optionalKey(Schema.String),
    url: Schema.URL,
    language: Schema.optionalKey(Schema.String),
    launchDate: Schema.optionalKey(Schema.DateTimeUtcFromString),
    usage: Schema.optionalKey(ApplicationFailure.read(ProcessUsage)),
    state: State,
    listeningPorts: Schema.Int.pipe(Schema.Array, ApplicationFailure.read),
}) {
    static readonly State = State;
    static readonly Report = DiagnosticReport;
    static readonly ActivationState = ActivationState;
    static readonly QuitMode = QuitMode;
    static readonly ObservationMode = ObservationMode;
    static readonly Watched = Instance.pipe(Schema.refine((instance): instance is WatchedInstance => instance.language !== undefined, { expected: 'an instance stating its interface language' }));
    static readonly byInstance = Function.memoize((rows: readonly Instance[]) => Record.fromIterableBy(rows, Struct.get('instance')));
    static readonly running = Function.memoize((rows: readonly Instance[]) => Record.filter(Instance.byInstance(rows), ({ state }) => !State.isAnyOf(['exited'])(state)));
    static readonly runs =
        ({ url }: Pick<Instance, 'url'>) =>
        (instance: Instance) =>
            instance.url.href === url.href && !State.isAnyOf(['exited'])(instance.state);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ActivationState, DiagnosticReport, Instance, ProcessUsage, State as InstanceState, UsageInterval, WindowSummary, type WatchedInstance };
