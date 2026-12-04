import { Function, Record, Schema, Struct } from 'effect';
import { Element } from '#/element';
import { ApplicationFailure } from '#/failure';

// --- [MODELS] --------------------------------------------------------------------------

const spent = {
    ...Struct.Record(['user', 'system', 'runnable', 'pageWait', 'performanceUser', 'performanceSystem', 'secureSystem', 'performanceSecureSystem', 'billedSystem', 'servicedSystem', 'childUser', 'childSystem', 'childElapsed'], Schema.DurationFromMillis),
    cpuByQoS: Schema.Record(Schema.String, Schema.DurationFromMillis),
    diskBytesRead: Schema.ByteSizeFromNumber,
    ...Struct.Record(
        [
            'diskBytesWritten',
            'logicalBytesWritten',
            'pageins',
            'pageCacheHits',
            'faults',
            'copyOnWriteFaults',
            'idleWakeups',
            'interruptWakeups',
            'contextSwitches',
            'machSystemCalls',
            'unixSystemCalls',
            'messagesSent',
            'messagesReceived',
            'instructions',
            'cycles',
            'performanceInstructions',
            'performanceCycles',
            'energy',
            'performanceEnergy',
            'billedEnergy',
            'servicedEnergy',
            'childPageins',
            'childIdleWakeups',
            'childInterruptWakeups',
        ],
        Schema.Finite,
    ),
};
const Usage = Schema.Struct({
    ...spent,
    ...Struct.Record(['footprint', 'peakFootprint', 'neuralFootprint'], Schema.ByteSizeFromNumber),
    ...Struct.Record(['threads', 'runningThreads', 'descriptors'], Schema.Int),
});
const Report = Schema.Struct({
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
});
const ended = {
    detail: Schema.Literals(['memory', 'codeSigning', 'decryption']).pipe(Schema.Array, Schema.optionalKey),
    reportPending: Schema.optionalKey(Schema.Boolean),
    report: Schema.optionalKey(ApplicationFailure.read(Report)),
};
const Termination = Schema.TaggedUnion({ status: { status: Schema.Int, ...ended }, signal: { signal: Schema.Int, ...ended }, unread: { failure: ApplicationFailure.Stated, ...ended } });
const Status = Schema.TaggedUnion({ launching: {}, responding: {}, unresponsive: { thread: Schema.Literals(['running', 'runnable', 'throttled', 'uninterruptible', 'sleeping', 'stopped', 'traced']) } });
const facts = (status: typeof Status.Type): readonly string[] => Status.matchOrElse(status, { unresponsive: ({ thread }) => [`main thread ${thread}`] }, () => []);
const State = Object.assign(
    Schema.TaggedUnion({
        running: {
            active: Schema.Boolean,
            status: Status,
            usage: Schema.optionalKey(ApplicationFailure.read(Schema.Struct({ cause: Schema.Literals(['running', 'runnable', 'paging', 'reading', 'writing', 'idle']), duration: Schema.DurationFromMillis, ...spent, end: Usage }))),
            windows: Schema.Array(
                Schema.Struct({
                    number: Element.WindowNumber,
                    title: Schema.optionalKey(Schema.String),
                    frame: Element.Frame,
                    onScreen: Schema.Boolean,
                    minimized: Schema.Boolean,
                    spaces: Schema.Array(Schema.Struct({ id: Schema.Natural, type: Schema.Natural, shown: Schema.Boolean, display: Schema.optionalKey(Schema.String.check(Schema.isGUID())) })),
                    container: Schema.optionalKey(Element.Ref),
                    kind: Schema.optionalKey(Element.cases.container.fields.kind),
                    document: Schema.optionalKey(Schema.String),
                    prompting: Schema.Boolean,
                    presented: Schema.Boolean,
                }),
            ),
            statusItems: Schema.optionalKey(ApplicationFailure.read(Schema.Natural)),
        },
        failed: { failure: ApplicationFailure.Stated },
        exited: { termination: Termination },
    }),
    { Status: Object.assign(Status, { facts }), Termination },
);
class Instance extends Schema.Class<Instance, { readonly brand: unique symbol }>('Instance')({
    instance: Schema.String.check(Schema.isPattern(/^\d+@\d+$/u)).pipe(Schema.brand('ProcessInstance')),
    identifier: Schema.String,
    name: Schema.optionalKey(Schema.String),
    url: Schema.URL,
    language: Schema.optionalKey(Schema.String),
    launchDate: Schema.optionalKey(Schema.DateTimeUtcFromString),
    usage: Schema.optionalKey(ApplicationFailure.read(Usage)),
    powerAssertions: Schema.optionalKey(ApplicationFailure.read(Schema.Record(Schema.String, Schema.Array(Schema.String)))),
    state: State,
    listeningPorts: Schema.Int.pipe(Schema.Array, ApplicationFailure.read),
}) {
    static readonly State = State;
    static readonly Report = Report;
    static readonly ActivationState = Schema.TaggedUnion({ background: {}, foreground: {}, restored: { back: Schema.Boolean } });
    static readonly QuitMode = Schema.Literals(['asking', 'saving', 'discarding', 'forcing']);
    static readonly ObservationMode = Schema.Literals(['passive', 'active']);
    static readonly Watched = Instance.pipe(Schema.refine((instance): instance is Instance & { readonly language: string } => instance.language !== undefined, { expected: 'instance with language' }));
    static readonly byInstance = Function.memoize((rows: readonly Instance[]) => Record.fromIterableBy(rows, Struct.get('instance')));
    static readonly running = Function.memoize((rows: readonly Instance[]) => Record.filter(Instance.byInstance(rows), ({ state }) => !State.isAnyOf(['exited'])(state)));
    static readonly runs =
        ({ url }: Pick<Instance, 'url'>) =>
        (instance: Instance) =>
            instance.url.href === url.href && !State.isAnyOf(['exited'])(instance.state);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Instance };
