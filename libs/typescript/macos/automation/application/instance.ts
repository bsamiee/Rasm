import { Array, Effect, Filter, Function, Option, Predicate, Record, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { AutomationError } from '#/errors';
import { InterfaceElement } from '#/interface/element';
import { omitDefault } from '#/omit-default';

// --- [TYPES] ---------------------------------------------------------------------------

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
const ResourceUsage = Schema.Struct({
    ...spent,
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
    name: Schema.optionalKey(Schema.String),
    executable: Schema.optionalKey(Schema.String),
    coalition: Schema.optionalKey(Schema.String),
    bundleIdentifier: Schema.optionalKey(Schema.String),
    event: Schema.optionalKey(Schema.String),
    exception: Schema.optionalKey(Schema.Struct({ type: Schema.String, signal: Schema.optionalKey(Schema.String), subtype: Schema.optionalKey(Schema.String), message: Schema.optionalKey(Schema.String), rawCodes: Schema.Finite.pipe(Schema.Array, Schema.optionalKey) })),
    termination: Schema.optionalKey(
        Schema.Struct({ namespace: Schema.String, code: Schema.optionalKey(Schema.Finite), indicator: Schema.optionalKey(Schema.String), byProc: Schema.optionalKey(Schema.String), reasons: Schema.String.pipe(Schema.Array, Schema.optionalKey), details: Schema.String.pipe(Schema.Array, Schema.optionalKey) }),
    ),
    applicationSpecificInformation: Schema.optionalKey(Schema.Record(Schema.String, Schema.Array(Schema.String))),
    virtualMemoryRegionInfo: Schema.optionalKey(Schema.String),
    ...Struct.Record(
        ['faultingThread', 'lastExceptionBacktrace'],
        Schema.Struct({ image: Schema.optionalKey(Schema.String), imageOffset: Schema.Finite, symbol: Schema.optionalKey(Schema.String), symbolLocation: Schema.optionalKey(Schema.Finite) }).pipe(Schema.Array, Schema.optionalKey),
    ),
});
const Window = Schema.Struct({
    number: InterfaceElement.WindowNumber,
    title: Schema.optionalKey(Schema.String),
    frame: InterfaceElement.Frame,
    onScreen: Schema.Boolean,
    minimized: omitDefault(Schema.Boolean, false),
    spaces: omitDefault(Schema.Array(Schema.Struct({ id: Schema.Natural, type: Schema.Natural, shown: Schema.Boolean, display: Schema.optionalKey(Schema.String.check(Schema.isGUID())) })), []),
    container: Schema.optionalKey(InterfaceElement.Ref),
    kind: Schema.optionalKey(InterfaceElement.cases.container.fields.kind),
    document: Schema.optionalKey(Schema.String),
    prompting: omitDefault(Schema.Boolean, false),
    presented: Schema.Boolean,
});
const ended = { detail: Schema.Literals(['memory', 'codeSigning', 'decryption']).pipe(Schema.Array, Schema.optionalKey), reportPending: Schema.optionalKey(Schema.Boolean), report: Schema.optionalKey(CrashReport) };
const Termination = Schema.TaggedUnion({ status: { status: Schema.Int, ...ended }, signal: { signal: Schema.Int, ...ended }, unread: { failure: AutomationError.Json, ...ended } });
const Status = Schema.TaggedUnion({
    launching: {},
    responding: {},
    unresponsive: { thread: Schema.optionalKey(Schema.Literals(['running', 'runnable', 'throttled', 'uninterruptible', 'sleeping', 'stopped', 'traced'])), threadFailure: Schema.optionalKey(AutomationError.Json), source: Schema.Literals(['windowServer', 'accessibility']) },
});
const State = Object.assign(
    Schema.TaggedUnion({
        running: {
            active: Schema.Boolean,
            status: Status,
            usage: Schema.optionalKey(AutomationError.Result(Schema.Struct({ cause: Schema.Literals(['running', 'runnable', 'paging', 'reading', 'writing', 'idle']), duration: Schema.DurationFromMillis, ...spent, end: ResourceUsage }))),
            windows: Schema.Array(Window),
            statusItems: Schema.optionalKey(AutomationError.Result(Schema.Natural)),
        },
        failed: { failure: AutomationError.Json },
        exited: { termination: Termination },
    }),
    { Status, Termination },
);
class Instance extends Schema.Opaque<Instance>()(
    Schema.Struct({
        instance: Schema.String.check(Schema.isPattern(/^\d+@\d+$/v)).pipe(Schema.brand('ProcessInstance')),
        identifier: Schema.String,
        name: Schema.optionalKey(Schema.String),
        url: Schema.URL,
        language: Schema.optionalKey(Schema.String),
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
    static readonly Watched = Instance.pipe(Schema.refine((instance): instance is Instance & { readonly language: string } => instance.language !== undefined, { expected: 'instance with language' }));
    static readonly windows = State.matchOrElse({ running: Struct.get('windows') }, Array.empty);
    static readonly frontWindow = (state: typeof State.Type) => {
        const shown = Instance.windows(state).filter(({ presented, kind }) => presented && kind !== 'menu');
        return Option.orElse(
            Array.findFirst(shown, ({ prompting, kind }) => prompting || kind === 'window'),
            () => Array.head(shown),
        );
    };
    static readonly byInstance = Function.memoize((rows: readonly Instance[]) => Record.fromIterableBy(rows, Struct.get('instance')));
    static readonly isAlive = ({ state }: Pick<Instance, 'state'>) => state._tag !== 'exited';
    static readonly running = Function.memoize((rows: readonly Instance[]) => Record.filter(Instance.byInstance(rows), Instance.isAlive));
    static readonly changes = (running: SubscriptionRef.SubscriptionRef<readonly Instance[]>, instance: Instance['instance']) =>
        running.pipe(
            SubscriptionRef.changes,
            Stream.map((rows) => Record.get(Instance.byInstance(rows), instance)),
        );
    static readonly exit = (running: SubscriptionRef.SubscriptionRef<readonly Instance[]>, instance: Instance['instance']) => Instance.changes(running, instance).pipe(Stream.dropWhile(Option.isNone), Stream.filter(Predicate.not(Option.exists(Instance.isAlive))), Stream.runHead, Effect.asVoid);
    static readonly runs =
        ({ url }: Pick<Instance, 'url'>) =>
        (instance: Instance) =>
            instance.url.href === url.href && Instance.isAlive(instance);
    static readonly forApplication =
        (rows: readonly Instance[], isAttached: (instance: Instance) => boolean) =>
        ({ url, identifier }: Pick<Instance, 'url' | 'identifier'>) => {
            const [own, elsewhere] = Array.partition(
                byIdentifier(rows).get(identifier) ?? [],
                Filter.fromPredicate((each: Instance) => each.url.href === url.href),
            );
            const [held, foreign] = Array.partition(elsewhere, Filter.fromPredicate(isAttached));
            return { matched: Array.isReadonlyArrayNonEmpty(own) ? own : held, foreign };
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const byIdentifier = Function.memoize((rows: readonly Instance[]) => Map.groupBy(Record.values(Instance.running(rows)), Struct.get('identifier')));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Instance };
