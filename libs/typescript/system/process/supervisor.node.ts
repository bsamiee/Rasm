import { execFileSync, fork, spawn } from 'node:child_process';
import { on, once } from 'node:events';
import { closeSync, linkSync, lstatSync, mkdirSync, openSync, readdirSync, readFileSync, realpathSync, renameSync, rmdirSync, rmSync, unlinkSync, writeFileSync } from 'node:fs';
import { createConnection, createServer, type Socket } from 'node:net';
import { dirname, resolve } from 'node:path';
import { text } from 'node:stream/consumers';
import { convertProcessSignalToExitCode } from 'node:util';
import { Array, ByteSize, Cause, Clock, Deferred, Duration, Effect, Equal, Exit, Function, Layer, Match, Predicate, Record, Result, Schedule, Schema, Stream, Struct, UndefinedOr } from 'effect';
import type { ChildProcess } from 'effect/process';
import { ProcessStat } from '#/process-stat';
import { Supervision } from '#/supervision';
import { ProcessTable } from '#/table';
import { ProcessTree } from '#/tree';

// --- [VALUES] --------------------------------------------------------------------------

const FILES = Supervision.files();
const INTERVALS = 4;
const ROW = /^\s*(?<pid>\d+)\s+(?<group>\d+)\s+(?<session>\S+)\s+(?<state>\S+)\s+(?<start>\S.*)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Members = Schema.Array(Schema.Tuple([Supervision.fields.pid, Supervision.fields.owner.fields.instance]));
const Status = Schema.toEncoded(Schema.Struct({ ...Supervision.Exit.fields, members: Schema.optionalKey(Members) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeJob = Schema.decodeEffect(Schema.fromJsonString(Supervision));
const decodeMembers = Schema.decodeSync(Schema.fromJsonString(Members));
const decodeRequest = Schema.decodeEffect(Schema.fromJsonString(Supervision.Request));
const decodeRow = Schema.decodeUnknownSync(Schema.Struct({ ...Struct.Record(['pid', 'group'], Schema.FiniteFromString), ...Struct.Record(['state', 'session'], Schema.NonEmptyString), start: Schema.DateTimeUtcFromString }));
const decodeStatus = Schema.decodeSync(Schema.fromJsonString(Status));
const encodeIdle = Schema.encodeSync(Schema.fromJsonString(Supervision.Idle));
const encode = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));
const diagnostic = Match.type<unknown>().pipe(
    Match.when(Schema.is(Schema.Struct({ syscall: Schema.optionalKey(Schema.String), code: Schema.String })), ({ syscall, code }) => (syscall === undefined ? code : `${syscall} ${code}`)),
    Match.when(Predicate.isError, ({ name }) => name),
    Match.orElse(() => 'supervision failed'),
);
const hasCode = (error: unknown, ...codes: readonly string[]) => Predicate.hasProperty(error, 'code') && Predicate.isString(error.code) && codes.includes(error.code);
const attempt = <A>(run: () => A, ...absent: readonly string[]) =>
    Result.try(run).pipe(
        Result.orElse((error) => (hasCode(error, ...absent) ? Result.succeed(undefined) : Result.fail(error))),
        Result.getOrThrow,
    );
const read = (file: string) => attempt(() => readFileSync(file, 'utf-8'), 'ENOENT', 'ESRCH');
const publish = (file: string, record: object, pending?: string) => {
    using staging = new DisposableStack();
    const part = pending ?? staging.adopt(`${file}.${process.pid}`, (path) => rmSync(path, { force: true }));
    const bytes = encode(record);
    writeFileSync(part, bytes, { flag: pending === undefined ? 'wx' : 'r+' });
    renameSync(part, file);
    return bytes;
};
const owns = (folder: string, file = '.') => {
    const held = lstatSync(file, { bigint: true, throwIfNoEntry: false });
    const target = lstatSync(folder, { bigint: true, throwIfNoEntry: false });
    return held !== undefined && target !== undefined && target.ino === held.ino && target.dev === held.dev;
};

// --- [PROCESS_GROUPS]

const linux = function* (target?: number) {
    const boot = readFileSync(ProcessStat.bootId, 'utf-8');
    const list = () => new Set(readdirSync(ProcessStat.root).filter(ProcessStat.isPid));
    const scan = (pids: ReadonlySet<string>) =>
        pids
            .values()
            .map((pid) => UndefinedOr.map(read(ProcessStat.file(pid, 'stat')), (stat) => Result.getOrThrow(ProcessStat.parse(stat, boot))))
            .filter(Predicate.isNotUndefined);
    const initial = target === undefined ? list() : new Set([String(target)]);
    yield* scan(initial);
    yield* target === undefined ? scan(list().difference(initial)) : [];
};
const darwin = () =>
    execFileSync('/bin/ps', ['-A', '-o', 'pid=,pgid=,sess=,stat=,lstart='], { env: { LC_ALL: 'C', TZ: 'UTC' }, encoding: 'utf-8' })
        .trim()
        .split('\n')
        .values()
        .map((line) => {
            const { start, ...row } = decodeRow(ROW.exec(line)?.groups);
            return { ...row, instance: ProcessStat.instanceOf(start) };
        });
const processes = process.platform === 'linux' ? linux : darwin;
const find = (pid: number) => processes(pid).find((row) => row.pid === pid);
const workers = (pid: number, session: string) =>
    process.platform === 'linux' && attempt(() => process.kill(-pid, 0), 'ESRCH') === undefined
        ? []
        : processes()
              .filter((row) => row.pid !== pid && row.group === pid && row.session === session && !ProcessStat.isDead(row.state) && (process.platform === 'linux' || attempt(() => process.kill(row.pid, 0), 'ESRCH') === true))
              .map((row) => [row.pid, row.instance] as const)
              .toArray();

// --- [LAUNCH]

const launch = Effect.fnUntraced(function* ({ command, args, destination, cwd, extendEnv, env }: typeof Supervision.Request.cases.Start.Type) {
    const directory = resolve(cwd ?? process.cwd());
    const root = Predicate.isString(destination) ? resolve(realpathSync(directory), destination) : destination.folder;
    const pending = Predicate.isString(destination) ? undefined : Supervision.files(root).pending;
    mkdirSync(dirname(root), { recursive: true });
    mkdirSync(root);
    process.chdir(root);
    const waiters = new Set<Socket>();
    const server = createServer((socket) => {
        waiters.add(socket);
        socket.on('error', Function.constVoid).once('close', () => {
            waiters.delete(socket);
        });
    });
    const exited = yield* Deferred.make<typeof Supervision.Exit.Encoded>();
    const clock = yield* Clock.Clock;
    const claimed = Effect.suspend(() => (owns(root) && (pending === undefined || owns(pending, FILES.reserved)) ? Effect.void : Effect.fail(new Cause.UnknownError({ code: 'launch cancelled' }))));
    const rollback = Effect.sync(() => {
        const reservation = pending !== undefined && owns(pending, FILES.reserved) ? [pending] : [];
        [...reservation, FILES.reserved, FILES.stdout, FILES.stderr, FILES.exit].forEach((file) => rmSync(file, { force: true }));
        return owns(root) ? attempt(() => rmdirSync(root), 'ENOENT') : undefined;
    });
    const worker = Effect.gen(function* () {
        yield* pending === undefined ? Effect.void : Effect.sync(() => linkSync(pending, FILES.reserved));
        yield* Effect.promise((signal) => once(server.listen(FILES.exit), 'listening', { signal }));
        const owner = yield* Effect.fromNullishOr(find(process.pid));
        yield* claimed;
        const start = yield* Clock.currentTimeMillis;
        const pid = yield* Effect.callback<number, Cause.UnknownError>((resume) => {
            using files = new DisposableStack();
            const open = (file: string) => files.adopt(openSync(file, 'wx'), closeSync);
            const child = spawn(command, args, { cwd: directory, env: Record.filter({ ...(extendEnv && process.env), ...env }, Predicate.isString), stdio: ['ignore', open(FILES.stdout), open(FILES.stderr)] });
            child
                .once('error', (error) => resume(Effect.fail(new Cause.UnknownError(error))))
                .once('spawn', () => resume(Effect.orDie(Effect.fromNullishOr(child.pid))))
                .once('exit', (exitCode, signal) => {
                    const end = clock.currentTimeMillisUnsafe();
                    const result = signal === null ? Effect.orDie(Effect.fromNullishOr(exitCode)) : Effect.succeed(convertProcessSignalToExitCode(signal));
                    Deferred.doneUnsafe(
                        exited,
                        Effect.map(result, (code) => ({ code, end })),
                    );
                });
        });
        return { pid, start, owner };
    }).pipe(Effect.onError(() => rollback));
    const status = yield* Effect.gen(function* () {
        const { pid, start, owner } = yield* worker;
        const reply = yield* Effect.suspend(() => {
            const leader = find(pid);
            const record = { folder: root, pid, start, session: owner.session, owner: Struct.pick(owner, Struct.keys(Supervision.fields.owner.fields)), ...(leader?.group === owner.pid && { instance: leader.instance }) } satisfies typeof Supervision.Encoded;
            return Effect.map(claimed, () => publish(FILES.receipt, record, pending));
        }).pipe(
            Effect.onError(() =>
                Effect.ensuring(
                    rollback,
                    Effect.sync(() => process.kill(-process.pid, 'SIGKILL')),
                ),
            ),
        );
        yield* Effect.ignoreCause(respond(reply));
        const outcome = yield* Deferred.await(exited);
        const members = Result.getOrUndefined(Result.try(() => workers(owner.pid, owner.session)));
        return { reply: publish(FILES.status, { ...outcome, members }), session: owner.session, members };
    }).pipe(
        Effect.onExit((exit) =>
            Effect.sync(() => {
                server.close();
                const reply = Exit.match(exit, { onFailure: () => '', onSuccess: Struct.get('reply') });
                waiters.forEach((socket) => {
                    socket.end(reply);
                });
            }),
        ),
    );
    yield* status.members?.length === 0
        ? Effect.void
        : Effect.repeat(
              Effect.sync(() => workers(process.pid, status.session)),
              { until: Array.isReadonlyArrayEmpty, schedule: Schedule.spaced('1 second') },
          );
});

// --- [REATTACHMENT]

const same = Schema.toEquivalence(Supervision.fields.owner);
const unchanged = Schema.toEquivalence(Members);
const wait = Effect.fnUntraced(function* ({ owner }: Supervision) {
    const record =
        read(FILES.status) ??
        (yield* Effect.tryPromise({ try: (signal) => text(createConnection({ path: FILES.exit, signal })), catch: (cause) => new Cause.UnknownError(cause) }).pipe(
            Effect.catchIf(
                ({ cause }) => hasCode(cause, 'ENOENT', 'ECONNREFUSED', 'ECONNRESET'),
                () => Effect.succeed(''),
            ),
        ));
    const parent = record === '' ? find(owner.pid) : undefined;
    const result = UndefinedOr.map(record === '' ? read(FILES.status) : record, decodeStatus);
    return result === undefined && parent !== undefined && !ProcessStat.isDead(parent.state) && same(parent, owner) && read(FILES.receipt) !== undefined ? yield* new Cause.UnknownError({ code: 'exit unavailable' }) : result;
});

const idle = Effect.fnUntraced(function* ({ pid, instance }: Supervision, quiet: Duration.Duration) {
    const { layer } = yield* Effect.promise(() => import('@effect/platform-node/NodeServices'));
    const sample = Effect.gen(function* () {
        const tree = yield* ProcessTree.read;
        const selected = yield* Effect.fromOption(tree.subtree(pid, { instance }));
        const [cpu, writes] = yield* Effect.all([selected.cpuTime(), selected.filesOpenForWrite()], { concurrency: 'unbounded' });
        return { members: selected.processes, cpu, writes };
    });
    const [first] = yield* Stream.fromEffectSchedule(Effect.result(sample), Schedule.spaced(Duration.divideUnsafe(quiet, INTERVALS))).pipe(
        Stream.sliding(INTERVALS + 1),
        Stream.filter(([initial, ...rest]) => rest.length === INTERVALS && (Result.isFailure(initial) ? rest.every(Result.isFailure) : rest.every(Equal.equals(initial)))),
        Stream.runHead,
        Effect.flatMap(Effect.fromOption),
        Effect.provide(Layer.provide(ProcessTable.layer, layer)),
    );
    return (
        read(FILES.status) ??
        (yield* Effect.fromResult(first).pipe(
            Effect.mapBoth({
                onFailure: (error) => new Cause.UnknownError({ code: `Cannot observe process ${pid}: ${error.message}` }),
                onSuccess: ({ members, cpu, writes }) => {
                    const write = writes.find(({ size }) => !ByteSize.isZero(size));
                    return encodeIdle({ count: members.length, cpu, ...(write && { write }) });
                },
            }),
        ))
    );
});

const observe = Effect.fnUntraced(function* (job: Supervision) {
    const { pid, session, instance, owner } = job;
    const members = workers(owner.pid, session);
    const anchor = members.length === 0 ? undefined : find(owner.pid);
    const active = anchor === undefined || same(anchor, owner) ? members : [];
    const previous = UndefinedOr.map(read(FILES.members), decodeMembers) ?? [];
    const completed = UndefinedOr.map(read(FILES.status), decodeStatus);
    const known = new Map([...(completed?.members ?? []), ...previous]);
    const identified = anchor !== undefined || active.length === 0 || active.some(([id, birth]) => known.get(id) === birth || (id === pid && birth === instance && completed === undefined));
    yield* identified ? Effect.void : new Cause.UnknownError({ code: 'unknown group' });
    yield* active.length > 0 && !unchanged(previous, active) ? Effect.sync(() => attempt(() => publish(FILES.members, active), 'ENOENT')) : Effect.void;
    return active;
});

const signalGroup = Effect.fnUntraced(function* (job: Supervision, signal?: ChildProcess.Signal) {
    const members = yield* observe(job);
    const claim = () => {
        linkSync(FILES.receipt, FILES.stop);
        return members;
    };
    const targets = signal === undefined ? attempt(claim, 'EEXIST', 'ENOENT') : members;
    const send = ([pid, instance]: (typeof members)[number]) =>
        Effect.sync(() => {
            const row = find(pid);
            const current = row?.group === job.owner.pid && row.session === job.session && row.instance === instance;
            return current ? attempt(() => process.kill(pid, signal ?? 'SIGTERM'), 'ESRCH') : undefined;
        });
    yield* Effect.forEach(targets ?? [], (member) => Effect.exit(send(member))).pipe(
        Effect.flatMap(Exit.asVoidAll),
        Effect.onError(() => (signal === undefined && targets !== undefined && owns(FILES.stop, FILES.receipt) ? Effect.sync(() => rmSync(FILES.stop, { force: true })) : Effect.void)),
    );
    return members;
});

const release = Effect.fnUntraced(function* (job: Supervision, grace?: Duration.Duration) {
    const empty = { until: Array.isReadonlyArrayEmpty, schedule: Schedule.spaced('50 millis') };
    const drain = Effect.andThen(wait(job), Effect.repeat(observe(job), empty));
    yield* grace === undefined ? drain : Effect.andThen(signalGroup(job), Effect.timeoutOrElse(drain, { duration: grace, orElse: () => Effect.andThen(Effect.repeat(signalGroup(job, 'SIGKILL'), empty), wait(job)) }));
    yield* owns(job.folder) ? Effect.sync(() => attempt(() => renameSync(FILES.receipt, FILES.released), 'ENOENT')) : Effect.void;
});

const remove = Effect.fnUntraced(function* (folder: string, record: string) {
    const removed =
        owns(folder) &&
        read(FILES.released) === record &&
        attempt(() => {
            readdirSync('.')
                .filter((name) => name !== FILES.released)
                .forEach((name) => rmSync(name, { recursive: true, force: true }));
            unlinkSync(FILES.released);
            return owns(folder);
        }, 'ENOENT');
    yield* removed === true ? Effect.sync(() => attempt(() => rmdirSync(folder), 'ENOENT')).pipe(Effect.onError(() => Effect.sync(() => writeFileSync(FILES.released, record, { flag: 'wx' })))) : Effect.void;
    return '';
});

const attach = Effect.fnUntraced(function* (request: Exclude<typeof Supervision.Request.Type, typeof Supervision.Request.cases.Start.Type>) {
    const stored = attempt(() => {
        process.chdir(request.process.folder);
        const receipt = read(FILES.receipt);
        return { receipt, record: receipt ?? (Supervision.Request.isAnyOf(['Stop', 'Release'])(request) ? read(FILES.released) : undefined) };
    }, 'ENOENT');
    const record = stored?.record;
    const job = record === undefined ? undefined : yield* decodeJob(record);
    return yield* record !== undefined && job?.matches(request.process) === true && owns(job.folder)
        ? Match.value(request).pipe(
              Match.tags({
                  Wait: ({ quiet }) => {
                      const exit = Effect.map(wait(job), (result) => encode(result ?? null));
                      return quiet === undefined || job.instance === undefined ? exit : Effect.raceFirst(exit, idle(job, quiet));
                  },
                  Signal: ({ signal }) => Effect.as(signalGroup(job, signal), ''),
              }),
              Match.orElse((action) => Effect.andThen(stored?.receipt === undefined ? Effect.void : release(job, 'grace' in action ? action.grace : undefined), remove(job.folder, record))),
          )
        : Effect.succeed(Supervision.Request.guards.Wait(request) ? encode(null) : '');
});

// --- [IPC]

const respond = (reply: string | { code: string }) =>
    process.connected
        ? Effect.callback<void, Cause.UnknownError>((resume) => {
              process.send?.(reply, (error: Error | null) => resume(error === null ? Effect.void : Effect.fail(new Cause.UnknownError(error))));
          })
        : Effect.void;
const exchange = Effect.fnUntraced(function* (input?: string) {
    const owner = input === undefined ? undefined : fork(import.meta.filename, { detached: true, execArgv: [], stdio: 'ignore' });
    const peer = owner ?? process;
    const messages = peer.connected ? Stream.fromAsyncIterable<readonly unknown[], Cause.UnknownError>(on(peer, 'message', { close: ['disconnect'] }), (cause) => new Cause.UnknownError(cause)) : Stream.empty;
    const dispatch = input === undefined ? Effect.void : Effect.sync(() => owner?.send(input));
    const reply = yield* Effect.andThen(dispatch, Stream.runHead(messages)).pipe(
        Effect.ensuring(
            Effect.sync(() => {
                owner?.unref();
                owner?.channel?.unref();
            }),
        ),
    );
    const [message] = yield* Effect.fromOption(reply, () => new Cause.UnknownError({ code: 'supervisor disconnected' }));
    return Predicate.isString(message) ? message : yield* new Cause.UnknownError(message);
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const program = Effect.gen(function* () {
    const child = process.send !== undefined;
    const input = yield* child ? exchange() : Effect.promise(() => text(process.stdin));
    const request = yield* decodeRequest(input);
    return yield* child
        ? Supervision.Request.matchOrElse(request, { Start: launch }, (job) => Effect.flatMap(attach(job), respond))
        : Effect.map(
              Supervision.Request.matchOrElse(request, { Signal: attach, Wait: attach }, () => exchange(input)),
              (reply) => process.stdout.write(reply),
          );
});

await Effect.runPromise(
    program.pipe(
        Effect.catchCause((cause) => {
            const failure = Cause.squash(cause);
            const message = diagnostic(Cause.isUnknownError(failure) ? failure.cause : failure);
            process.exitCode = 1;
            return process.connected ? Effect.ignore(respond({ code: message })) : Effect.sync(() => process.stderr.write(message));
        }),
    ),
);
