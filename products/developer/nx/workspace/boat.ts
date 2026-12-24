import { Array, Config, Context, Duration, Effect, Exit, FileSystem, Number, Option, Schedule, Schema, Struct } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { Host } from 'effect/net';

// --- [VALUES] --------------------------------------------------------------------------

const PATIENCE = Duration.seconds(10);
const PACE = Schedule.min([Schedule.exponential('100 millis', 1.5), Schedule.spaced('1 second')]).pipe(Schedule.jittered);
const TRANSITIONS: ReadonlySet<string | undefined> = new Set(['idempotency_in_progress', 'sandbox_restoring', 'sandbox_securing', 'sandbox_starting', 'IP_RATE_LIMIT_EXCEEDED']);

// --- [TYPES] ---------------------------------------------------------------------------

const Size = Schema.Literals(['small', 'default', 'large', 'xlarge']);
const Instant = Schema.OptionFromOptionalNullOr(Schema.DateTimeUtcFromString);
const Text = Schema.OptionFromOptionalNullOr(Schema.String);

const Message = Struct.Record(['code', 'message'], Schema.optionalKey(Schema.String));
const Fault = Schema.Struct({
    ...Message,
    ...Struct.Record(['retryAfter', 'retryAfterSeconds'], Schema.optionalKey(Schema.Finite)),
    error: Schema.optionalKey(Schema.Union([Schema.String, Schema.Struct({ ...Message, details: Schema.optionalKey(Schema.Struct({ retryable: Schema.optionalKey(Schema.Boolean), retryAfter: Schema.optionalKey(Schema.Finite) })) })])),
});
const Window = Schema.Struct({ remaining: Schema.Int }).pipe(Schema.NullOr, Schema.optionalKey);
const Limits = Schema.Struct({
    canStart: Schema.Boolean,
    activeSandboxes: Schema.Int,
    maxActiveSandboxes: Schema.Int,
    starts: Schema.Struct({ minute: Window, hour: Window, day: Window }),
    nextStartDollars: Schema.OptionFromOptionalNullOr(Schema.Finite),
    planIncluded: Schema.OptionFromOptionalNullOr(Schema.Struct({ vmHoursRemaining: Schema.Finite })),
    machineTypes: Schema.Array(Schema.Struct({ type: Size, available: Schema.Boolean })),
});

const Machine = Schema.Struct({ id: Schema.String, state: Schema.Literals(['ready', 'idle', 'running']), type: Size, vcpu: Schema.Int, memoryGB: Schema.Finite });
const Sandbox = Schema.Struct({
    id: Schema.String,
    state: Schema.Literals(['init', 'provisioning', 'provisioned', 'cloning', ...Machine.fields.state.literals, 'archiving', 'archived', 'error', 'cancelled']),
    type: Schema.optionalKey(Size),
    vcpu: Schema.optionalKey(Schema.Int),
    memoryGB: Schema.optionalKey(Schema.Finite),
    error: Text,
    health: Text,
    healthCode: Text,
    archiveAfter: Instant,
    lastReboot: Schema.OptionFromOptionalNullOr(Schema.Struct({ at: Schema.DateTimeUtcFromString, reason: Schema.Literals(['crash', 'clean', 'unknown']) })),
});
const Info = Schema.Struct({ sandbox: Sandbox });
const Access = Schema.Struct({ hostKey: Schema.Trim.check(Schema.isNonEmpty()), sshUser: Schema.NonEmptyString, machineIp: Schema.OptionFromOptionalNullOr(Schema.HostFromString), sshEndpoint: Schema.OptionFromOptionalNullOr(Schema.HostPortFromString) });
const Deletion = Schema.Struct({ operation: Schema.Struct({ id: Schema.String, status: Schema.Literals(['pending', 'processing', 'blocked', 'completed']), stage: Text, expectedBy: Instant, completedAt: Instant }) });
const Usage = Schema.Struct({
    seconds: Schema.Finite,
    billingMultiplier: Schema.Finite,
    dollars: Schema.Finite,
    running: Schema.Boolean,
    peakMemoryBytes: Schema.OptionFromOptionalNullOr(Schema.ByteSizeFromNumber),
    peakCpu: Schema.OptionFromOptionalNullOr(Schema.Finite),
    oomKills: Schema.OptionFromOptionalNullOr(Schema.Int),
});

class BoatError extends Schema.TaggedError<BoatError, { readonly brand: unique symbol }>()('BoatError', {
    reason: Schema.TaggedUnion({
        Refused: { status: Schema.Int, code: Schema.optionalKey(Schema.String), detail: Schema.String, retryAfter: Schema.Duration },
        Unresolved: { detail: Schema.String, retryAfter: Schema.Duration, cause: Schema.optionalKey(Schema.Defect()) },
        Invalid: { detail: Schema.String, cause: Schema.Defect() },
        Ended: { id: Schema.String, state: Sandbox.fields.state, detail: Schema.String },
    }),
}) {
    override get message() {
        return `Boat ${this.reason._tag.toLowerCase()}: ${this.reason.detail}`;
    }
}

class Boat extends Context.Service<Boat>()('@rasm/nx-workspace/boat', {
    make: Effect.gen(function* () {
        const [http, files] = yield* Effect.all([HttpClient.HttpClient, FileSystem.FileSystem]);
        const token = yield* Config.NonEmptyString('BOAT_API_KEY_FILE').pipe(Effect.flatMap((file) => files.readFileString(file)));
        const client = http.pipe(
            HttpClient.mapRequest((request) => request.pipe(HttpClientRequest.prependUrl('https://boat.dev/api/v1'), HttpClientRequest.bearerToken(token.trim()), HttpClientRequest.setHeader('x-boat-org', 'personal'))),
            HttpClient.filterOrElse(({ status }) => status < 300, refuse),
        );

        const call = <A, I>(schema: Schema.Codec<A, I>) => {
            const decode = HttpClientResponse.schemaBodyJson(schema);
            return (request: HttpClientRequest.HttpClientRequest) =>
                client.execute(request).pipe(Effect.flatMap(decode), Effect.catchTags({ HttpClientError: (cause) => (cause.reason._tag === 'TransportError' ? unresolved(cause) : invalid(cause)), SchemaError: invalid }), Effect.retry(resolution), Effect.timeout(PATIENCE), Effect.catchTag('TimeoutError', unresolved));
        };
        const read = call(Info);
        const capacity = call(Limits)(HttpClientRequest.get('/limits')).pipe(
            Effect.map(({ canStart, activeSandboxes, maxActiveSandboxes, starts, nextStartDollars, planIncluded, machineTypes }) => {
                const windows = [starts.minute, starts.hour, starts.day].flatMap(Array.fromNullishOr);
                return {
                    types: machineTypes.filter(Struct.get('available')).map(Struct.get('type')),
                    starts: canStart ? Math.max(0, Number.ReducerMin.combineAll([maxActiveSandboxes - activeSandboxes, ...windows.map(Struct.get('remaining'))])) : 0,
                    nextStartDollars,
                    includedHours: Option.map(planIncluded, Struct.get('vmHoursRemaining')),
                };
            }),
            Effect.withSpan('Boat.capacity'),
        );

        const start = Effect.fnUntraced(function* (attempt: string, body: object) {
            const { sandbox } = yield* read(HttpClientRequest.post('/sandboxes', { headers: { 'idempotency-key': attempt } }).pipe(HttpClientRequest.bodyJsonUnsafe(body)));
            const { id } = sandbox;
            const dispose = yield* call(Deletion)(HttpClientRequest.delete(`/sandboxes/${id}`, { headers: { 'x-ascii-confirm-delete': id } })).pipe(
                Effect.map(({ operation }) => Option.some(operation)),
                Effect.catchIf(isAbsent, () => Effect.succeedNone),
                Effect.cachedWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
            );
            return { sandbox, dispose };
        });
        const settle = Effect.fnUntraced(function* (created: typeof Sandbox.Type) {
            const { id } = created;
            const sandbox = yield* isStarting(created.state) ? read(HttpClientRequest.get(`/sandboxes/${id}`)).pipe(Effect.map(Struct.get('sandbox')), Effect.repeat({ schedule: PACE, until: ({ state }) => !isStarting(state) })) : Effect.succeed(created);
            return yield* isMachine(sandbox) ? Effect.succeed(Struct.pick(sandbox, ['id', 'type', 'vcpu', 'memoryGB'])) : new BoatError({ reason: { _tag: 'Ended', id, state: sandbox.state, detail: Option.getOrElse(sandbox.error, () => `${id} is ${sandbox.state}`) } });
        });
        const authorize = Effect.fnUntraced(function* (id: string, key: string) {
            const { hostKey, sshUser, machineIp, sshEndpoint } = yield* call(Access)(HttpClientRequest.post(`/sandboxes/${id}/sshkey`).pipe(HttpClientRequest.bodyJsonUnsafe({ key })));
            const address = yield* Option.match(sshEndpoint, {
                onSome: ({ host, port }) => Effect.succeed({ host: Host.formatHost(host), port }),
                onNone: () =>
                    Effect.fromOption(
                        Option.map(machineIp, (host) => ({ host: Host.formatHost(host) })),
                        () => new BoatError({ reason: { _tag: 'Unresolved', detail: `${id} has no SSH address`, retryAfter: Duration.zero } }),
                    ),
            });
            return { ...address, name: id, user: sshUser, trust: { _tag: 'HostKeys', keys: [hostKey] } } as const;
        });

        return {
            capacity,
            acquire: Effect.fn('Boat.acquire')(
                function* (request: { readonly attempt: string; readonly type: typeof Size.Type; readonly publicKey: string; readonly labels?: Readonly<Record<string, string>>; readonly lease: Duration.Duration; readonly startup: Duration.Duration }) {
                    const { attempt, type, publicKey, labels, lease } = request;
                    const ttlSeconds = yield* seconds(Math.ceil(Duration.toSeconds(lease)));
                    const { sandbox, dispose } = yield* Effect.acquireRelease(start(attempt, { type, labels: { ...labels, attempt }, failFast: true, noEnv: true, snapshots: false, ttlSeconds }), (guest) => guest.dispose.pipe(Effect.ignore({ log: 'Warn', message: `${guest.sandbox.id} stays until its lease ends` })));
                    yield* Effect.annotateCurrentSpan('boat.sandbox.id', sandbox.id);
                    const machine = yield* settle(sandbox);
                    return { ...machine, ssh: yield* authorize(machine.id, publicKey), dispose };
                },
                (effect, { startup, lease }) => effect.pipe(Effect.timeout(Duration.min(startup, lease)), Effect.catchTag('TimeoutError', unresolved)),
            ),
            inspect: Effect.fn('Boat.inspect')((id: string) =>
                read(HttpClientRequest.get(`/sandboxes/${id}`, { urlParams: { include: 'healthCode' } })).pipe(
                    Effect.map(({ sandbox }) => Option.some(sandbox)),
                    Effect.catchIf(isAbsent, () => Effect.succeedNone),
                ),
            ),
            deletion: Effect.fn('Boat.deletion')((operation: string) => call(Deletion)(HttpClientRequest.get(`/deletion-operations/${operation}`)).pipe(Effect.map(Struct.get('operation')))),
            usage: Effect.fn('Boat.usage')((id: string) => call(Usage)(HttpClientRequest.get(`/sandboxes/${id}/usage`, { urlParams: { include: 'peakMemoryBytes,peakCpu,oomKills' } }))),
        };
    }),
}) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const seconds = Schema.decodeEffect(Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 2_592_000 })));
const isMachine = Schema.is(Machine);
const isStarting = Schema.is(Schema.Literals(['init', 'provisioning', 'provisioned', 'cloning']));
const isAbsent = ({ reason }: BoatError) => reason._tag === 'Refused' && reason.status === 404;

const invalid = (cause: Error) => new BoatError({ reason: { _tag: 'Invalid', detail: cause.message, cause } });
const unresolved = (cause: Error) => new BoatError({ reason: { _tag: 'Unresolved', detail: cause.message, retryAfter: Duration.zero, cause } });
const decodeFault = Schema.decodeUnknownOption(Fault);
const refuse = Effect.fnUntraced(function* ({ status, headers, json }: HttpClientResponse.HttpClientResponse) {
    const fault = yield* json.pipe(Effect.option, Effect.map(Option.flatMap(decodeFault)), Effect.map(Option.getOrElse(() => Fault.make({}))));
    const error = typeof fault.error === 'string' ? { code: fault.error, message: undefined, details: undefined } : fault.error;
    const code = fault.code ?? error?.code;
    const detail = fault.message ?? error?.message ?? code ?? `HTTP ${status}`;
    const retryAfter = Duration.seconds(fault.retryAfterSeconds ?? fault.retryAfter ?? error?.details?.retryAfter ?? Option.getOrElse(Number.parse(headers['retry-after'] ?? ''), () => 0));
    const retry = code !== 'no_ready_machine' && (error?.details?.retryable ?? (status >= 500 || TRANSITIONS.has(code)));
    return yield* new BoatError({ reason: retry ? { _tag: 'Unresolved', detail, retryAfter } : { _tag: 'Refused', status, detail, retryAfter, ...(code !== undefined && { code }) } });
});
const resolution = PACE.pipe(
    Schedule.setInputType<BoatError>(),
    Schedule.while(({ input: { reason } }) => reason._tag === 'Unresolved' && Duration.isLessThan(reason.retryAfter, PATIENCE)),
    Schedule.modifyDelay(({ input: { reason }, duration }) => Effect.succeed(reason._tag === 'Unresolved' ? Duration.max(duration, reason.retryAfter) : duration)),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Boat };
