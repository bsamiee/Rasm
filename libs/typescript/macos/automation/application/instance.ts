import { Array, Option, Schema, Struct } from 'effect';
import { AutomationError } from '#/errors';
import { InterfaceElement } from '#/interface/element';
import { omitDefault } from '#/omit-default';

// --- [TYPES] ---------------------------------------------------------------------------

const usageFields = {
    ...Struct.Record(['user', 'system', 'runnable', 'pageWait', 'performanceUser', 'performanceSystem', 'secureSystem', 'performanceSecureSystem', 'billedSystem', 'servicedSystem', 'childUser', 'childSystem', 'childElapsed'], Schema.DurationFromMillis),
    cpuByQoS: Schema.Record(Schema.String, Schema.DurationFromMillis),
    diskBytesRead: Schema.ByteSizeFromNumber,
    ...Struct.Record(
        [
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
            'childPageins',
            'childIdleWakeups',
            'childInterruptWakeups',
            'diskBytesWritten',
            'logicalBytesWritten',
            'instructions',
            'cycles',
            'performanceInstructions',
            'performanceCycles',
            'energy',
            'performanceEnergy',
            'billedEnergy',
            'servicedEnergy',
        ],
        Schema.Finite,
    ),
};

const ResourceUsage = Schema.Struct({
    ...usageFields,
    ...Struct.Record(['footprint', 'peakFootprint', 'intervalPeakFootprint', 'resident', 'wired', 'virtual', 'neuralFootprint', 'peakNeuralFootprint', 'intervalPeakNeuralFootprint', 'conclaveFootprint'], Schema.ByteSizeFromNumber),
    uptime: Schema.DurationFromMillis,
    executableUUID: Schema.String.check(Schema.isGUID()),
    runsReslide: Schema.Boolean,
    ...Struct.Record(['threads', 'runningThreads', 'priority', 'descriptors'], Schema.Int),
});

const CrashReport = Schema.Struct({
    url: Schema.URL,
    kind: Schema.Literals(['crash', 'hang', 'diag', 'spin']),
    date: Schema.DateTimeUtcFromString,
    pid: Schema.Int,
    launched: Schema.optionalKey(Schema.DateTimeUtcFromString),
    ...Struct.Record(['name', 'executable', 'coalition', 'bundleIdentifier', 'event'], Schema.optionalKey(Schema.String)),
    exception: Schema.optionalKey(Schema.Struct({ type: Schema.String, signal: Schema.optionalKey(Schema.String), subtype: Schema.optionalKey(Schema.String), message: Schema.optionalKey(Schema.String), rawCodes: Schema.Finite.pipe(Schema.Array, Schema.optionalKey) })),
    termination: Schema.optionalKey(
        Schema.Struct({ namespace: Schema.String, code: Schema.optionalKey(Schema.Finite), indicator: Schema.optionalKey(Schema.String), byProc: Schema.optionalKey(Schema.String), reasons: Schema.String.pipe(Schema.Array, Schema.optionalKey), details: Schema.String.pipe(Schema.Array, Schema.optionalKey) }),
    ),
    applicationSpecificInformation: Schema.optionalKey(Schema.Record(Schema.String, Schema.Array(Schema.String))),
    virtualMemoryRegionInfo: Schema.optionalKey(Schema.String),
    ...Struct.Record(['faultingThread', 'lastExceptionBacktrace'], Schema.Struct({ image: Schema.optionalKey(Schema.String), imageOffset: Schema.Finite, symbol: Schema.optionalKey(Schema.String), symbolLocation: Schema.optionalKey(Schema.Finite) }).pipe(Schema.Array, Schema.optionalKey)),
});

const SpaceType = Schema.Struct({ source: Schema.Literals(['direct', 'iterator', 'dictionary']), code: Schema.Finite.check(Schema.isUint32()), kind: Schema.Literals(['desktop', 'fullscreen', 'system', 'unmanaged', 'tiled', 'unknown']) });

const Space = Schema.Struct({
    id: InterfaceElement.Unsigned,
    type: Schema.optionalKey(SpaceType),
    shown: Schema.Boolean,
    display: Schema.optionalKey(Schema.String.check(Schema.isGUID())),
    name: Schema.optionalKey(Schema.String),
    owners: Schema.optionalKey(Schema.Array(Schema.Int)),
    ...Struct.Record(['level', 'compatibilityID'], Schema.optionalKey(Schema.Int)),
});

const Window = Schema.Struct({
    number: InterfaceElement.WindowNumber,
    title: Schema.optionalKey(Schema.String),
    frame: InterfaceElement.Frame,
    onScreen: Schema.Boolean,
    minimized: omitDefault(Schema.Boolean, false),
    spaces: omitDefault(Schema.Array(Space), []),
    container: Schema.optionalKey(InterfaceElement.Ref),
    kind: Schema.optionalKey(InterfaceElement.cases.container.fields.kind),
    document: Schema.optionalKey(Schema.String),
    prompting: omitDefault(Schema.Boolean, false),
    presented: Schema.Boolean,
});

const terminationFields = { detail: Schema.Literals(['memory', 'codeSigning', 'decryption']).pipe(Schema.Array, Schema.optionalKey), reportPending: Schema.optionalKey(Schema.Boolean), report: Schema.optionalKey(CrashReport) };
const Termination = Schema.TaggedUnion({ status: { status: Schema.Int, ...terminationFields }, signal: { signal: Schema.Int, ...terminationFields }, unread: { failure: AutomationError.Json, ...terminationFields } });

const Status = Schema.TaggedUnion({
    launching: {},
    responding: {},
    unresponsive: { thread: Schema.optionalKey(Schema.Literals(['running', 'runnable', 'throttled', 'uninterruptible', 'sleeping', 'stopped', 'traced'])), threadFailure: Schema.optionalKey(AutomationError.Json), source: Schema.Literals(['windowServer', 'accessibility']) },
});

const State = Schema.TaggedUnion({
    running: {
        active: Schema.Boolean,
        status: Status,
        usage: Schema.optionalKey(AutomationError.Result(Schema.Struct({ cause: Schema.Literals(['running', 'runnable', 'paging', 'reading', 'writing', 'idle']), duration: Schema.DurationFromMillis, ...usageFields, end: ResourceUsage }))),
        windows: Schema.Array(Window),
        statusItems: Schema.optionalKey(AutomationError.Result(Schema.Natural)),
        ...Struct.Record(['windowFailure', 'inputFailure', 'statusItemFailure'], Schema.optionalKey(AutomationError.Json)),
    },
    failed: { failure: AutomationError.Json },
    exited: { termination: Termination },
});

const process = Schema.String.check(
    Schema.makeFilter(
        (identity) => {
            const [pid, started] = identity.split('@');
            return /^[1-9]\d{0,9}@\d{1,20}$/v.test(identity) && Number(pid) <= 2 ** 31 - 1 && isStarted(started);
        },
        { expected: 'process ID and start generation separated by @' },
    ),
).pipe(Schema.brand('ProcessInstance'));

class Instance extends Schema.Opaque<Instance>()(
    Schema.Struct({
        instance: process,
        identifier: Schema.String,
        name: Schema.optionalKey(Schema.String),
        url: Schema.URL,
        language: Schema.optionalKey(Schema.String),
        referenceScope: Schema.optionalKey(Schema.String.check(Schema.isUUID())),
        launchDate: Schema.optionalKey(Schema.DateTimeUtcFromString),
        usage: Schema.optionalKey(AutomationError.Result(ResourceUsage)),
        powerAssertions: Schema.optionalKey(AutomationError.Result(Schema.Record(Schema.String, Schema.Array(Schema.String)))),
        state: State,
        listeningPorts: Schema.Int.pipe(Schema.Array, AutomationError.Result),
    }),
) {
    static readonly CrashReport = CrashReport;
    static readonly State = State;
    static readonly ActivationState = Schema.TaggedUnion({ background: {}, foreground: {}, restored: { back: Schema.Boolean } });
    static readonly QuitMode = Schema.Literals(['asking', 'saving', 'discarding', 'forcing']);
    static readonly ObservationMode = Schema.Literals(['passive', 'active']);
    static readonly Watched = Instance.pipe(Schema.refine((instance): instance is Instance & { readonly language: string; readonly referenceScope: string } => instance.language !== undefined && instance.referenceScope !== undefined, { expected: 'instance with language and reference scope' }));

    static readonly windows = State.matchOrElse({ running: Struct.get('windows') }, Array.empty);

    static readonly frontWindow = (state: typeof State.Type) => {
        const presentedWindows = Instance.windows(state).filter(({ presented, kind }) => presented && kind !== 'menu');
        return Option.orElse(
            Array.findFirst(presentedWindows, ({ prompting, kind }) => prompting || kind === 'window'),
            () => Array.head(presentedWindows),
        );
    };

    static readonly isRunning = ({ state }: Pick<Instance, 'state'>) => state._tag !== 'exited';
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isStarted = Schema.is(InterfaceElement.Unsigned);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Instance };
