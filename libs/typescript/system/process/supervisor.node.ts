import { execFileSync, fork, spawn } from 'node:child_process';
import { once } from 'node:events';
import { closeSync, linkSync, lstatSync, mkdirSync, openSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { createConnection, createServer, type Socket } from 'node:net';
import { dirname, resolve } from 'node:path';
import { text } from 'node:stream/consumers';
import { convertProcessSignalToExitCode } from 'node:util';
import { Array, Cause, Clock, DateTime, Deferred, Effect, Exit, Function, Match, Predicate, Record, Result, Schedule, Schema, Struct, UndefinedOr } from 'effect';
import type { ChildProcess } from 'effect/process';
import { processStat } from '#/process-stat';
import { Supervision } from '#/supervision';

// --- [VALUES] --------------------------------------------------------------------------

const DEAD = /^[XZx]/v;
const EXIT = 'exit';
const ROW = /^\s*(?<pid>\d+)\s+(?<group>\d+)\s+(?<session>\S+)\s+(?<state>\S+)\s+(?<start>\S.*)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Members = Schema.Array(Schema.Tuple([Supervision.fields.pid, Supervision.fields.owner.fields.instance]));
const Status = Schema.toEncoded(Schema.Struct({ ...Supervision.Exit.fields, members: Schema.optionalKey(Members) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeJob = Schema.decodeEffect(Schema.fromJsonString(Supervision));
const decodeMembers = Schema.decodeSync(Schema.fromJsonString(Members));
const decodeRequest = Schema.decodeUnknownEffect(Schema.fromJsonString(Supervision.Request));
const decodeRow = Schema.decodeUnknownSync(Schema.Struct({ ...Struct.Record(['pid', 'group'], Schema.FiniteFromString), ...Struct.Record(['state', 'session'], Schema.NonEmptyString), start: Schema.DateTimeUtcFromString }));
const decodeStatus = Schema.decodeSync(Schema.fromJsonString(Status));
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
const publish = (file: string, record: object) => {
    using staging = new DisposableStack();
    const part = `${file}.${process.pid}`;
    staging.defer(() => rmSync(part, { force: true }));
    const bytes = encode(record);
    writeFileSync(part, bytes);
    renameSync(part, file);
    return bytes;
};

// --- [PROCESS_GROUPS]

const linux = (target?: number) => {
    const boot = readFileSync('/proc/sys/kernel/random/boot_id', 'utf-8');
    const pids = target === undefined ? readdirSync('/proc').filter((name) => /^\d+$/v.test(name)) : [target];
    return pids
        .values()
        .map((pid) => UndefinedOr.map(read(`/proc/${pid}/stat`), (stat) => Result.getOrThrow(processStat(stat, boot))))
        .filter(Predicate.isNotUndefined);
};
const darwin = () =>
    execFileSync('/bin/ps', ['-A', '-o', 'pid=,pgid=,sess=,stat=,lstart='], { env: { LC_ALL: 'C', TZ: 'UTC' }, encoding: 'utf-8' })
        .trim()
        .split('\n')
        .values()
        .map((line) => {
            const { start, ...row } = decodeRow(ROW.exec(line)?.groups);
            return { ...row, instance: `${DateTime.toEpochSeconds(start)}` };
        });
const processes = process.platform === 'linux' ? linux : darwin;
const find = (pid: number) => processes(pid).find((row) => row.pid === pid);
const send = (pid: number, signal: ChildProcess.Signal | 0) => attempt(() => process.kill(-pid, signal), 'ESRCH');
const group = (pid: number, session?: string) =>
    process.platform === 'linux' && send(pid, 0) === undefined
        ? []
        : processes()
              .filter((row) => row.group === pid && (session === undefined || row.session === session) && !DEAD.test(row.state))
              .map((row) => [row.pid, row.instance] as const)
              .toArray();

// --- [LAUNCH]

const launch = Effect.fnUntraced(function* ({ command, args, folder, cwd, extendEnv, env }: typeof Supervision.Request.cases.Start.Type) {
    const directory = resolve(cwd ?? process.cwd());
    const root = Predicate.isString(folder) ? resolve(realpathSync(directory), folder) : folder.reserved;
    const pending = Predicate.isString(folder) ? resolve(root, 'receipt.part') : Supervision.reservation(root);
    mkdirSync(dirname(root), { recursive: true });
    mkdirSync(root);
    const waiters = new Set<Socket>();
    const server = createServer((socket) => {
        waiters.add(socket);
        socket.on('error', Function.constVoid).once('close', () => {
            waiters.delete(socket);
        });
    });
    const exited = yield* Deferred.make<number>();
    const worker = Effect.gen(function* () {
        process.chdir(root);
        const files = yield* Effect.acquireDisposable(Effect.sync(() => new DisposableStack()));
        const open = (file: string, flag = 'wx') => files.adopt(openSync(file, flag), closeSync);
        const receipt = open(pending, Predicate.isString(folder) ? 'wx' : 'r+');
        yield* Effect.promise((signal) => once(server.listen(EXIT), 'listening', { signal }));
        const owner = yield* Effect.fromNullishOr(find(process.pid));
        const start = yield* Clock.currentTimeMillis;
        const pid = yield* Effect.callback<number, Cause.UnknownError>((resume) => {
            const child = spawn(command, args, { cwd: directory, env: Record.filter({ ...(extendEnv && process.env), ...env }, Predicate.isString), detached: true, stdio: ['ignore', open('stdout'), open('stderr')] });
            child
                .once('error', (error) => resume(Effect.fail(new Cause.UnknownError(error))))
                .once('spawn', () => resume(Effect.orDie(Effect.fromNullishOr(child.pid))))
                .once('exit', (code, signal) => {
                    Deferred.doneUnsafe(exited, signal === null ? Effect.orDie(Effect.fromNullishOr(code)) : Effect.succeed(convertProcessSignalToExitCode(signal)));
                });
        });
        return yield* Effect.sync(() => {
            const leader = find(pid);
            const session = leader?.session;
            const reply = encode({ folder: root, pid, start, owner: Struct.pick(owner, Struct.keys(Supervision.fields.owner.fields)), ...(leader && Struct.pick(leader, ['instance', 'session'])) } satisfies typeof Supervision.Encoded);
            writeFileSync(receipt, reply);
            renameSync(pending, 'receipt');
            return { pid, session, reply };
        }).pipe(Effect.onError(() => Effect.sync(() => send(pid, 'SIGKILL'))));
    }).pipe(
        Effect.onError(() =>
            Effect.sync(() => {
                rmSync(pending, { force: true });
                rmSync(root, { recursive: true, force: true });
            }),
        ),
        Effect.scoped,
    );
    return yield* Effect.gen(function* () {
        const { pid, session, reply } = yield* worker;
        yield* Effect.ignoreCause(respond(reply));
        const code = yield* Deferred.await(exited);
        const end = yield* Clock.currentTimeMillis;
        const members = UndefinedOr.map(session, (id) => Result.getOrUndefined(Result.try(() => group(pid, id))));
        return publish('status', { code, end, members });
    }).pipe(
        Effect.onExit((exit) =>
            Effect.sync(() => {
                server.close();
                const reply = Exit.match(exit, { onFailure: () => '', onSuccess: Function.identity });
                waiters.forEach((socket) => {
                    socket.end(reply);
                });
            }),
        ),
    );
});

// --- [REATTACHMENT]

const same = Schema.toEquivalence(Supervision.fields.owner);
const unchanged = Schema.toEquivalence(Members);
const wait = Effect.fnUntraced(function* ({ owner }: Supervision) {
    const record =
        read('status') ??
        (yield* Effect.tryPromise({ try: (signal) => text(createConnection({ path: EXIT, signal })), catch: (cause) => new Cause.UnknownError(cause) }).pipe(
            Effect.catchIf(
                ({ cause }) => hasCode(cause, 'ENOENT', 'ECONNREFUSED', 'ECONNRESET'),
                () => Effect.succeed(''),
            ),
        ));
    const parent = record === '' ? find(owner.pid) : undefined;
    const result = UndefinedOr.map(record === '' ? read('status') : record, decodeStatus);
    return result === undefined && parent !== undefined && !DEAD.test(parent.state) && same(parent, owner) && read('receipt') !== undefined ? yield* new Cause.UnknownError({ code: 'exit unavailable' }) : result;
});

const observe = Effect.fnUntraced(function* (job: Supervision) {
    const { pid, session, instance } = job;
    const recorded = read('status');
    const members = group(pid, session);
    const previous = UndefinedOr.map(read('members'), decodeMembers) ?? [];
    const snapshot = new Map(members);
    const pending = recorded === undefined && snapshot.size > 0 && !snapshot.has(pid) && !previous.some(([id, birth]) => snapshot.get(id) === birth);
    const completed = pending ? yield* wait(job) : UndefinedOr.map(recorded, decodeStatus);
    const live = pending ? group(pid, session) : members;
    const leader = live.find(([id]) => id === pid);
    const known = new Map([...previous, ...(completed?.members ?? [])]);
    const identified = leader === undefined ? live.length === 0 || live.some(([id, birth]) => known.get(id) === birth) : instance !== undefined || completed !== undefined;
    yield* identified ? Effect.void : new Cause.UnknownError({ code: 'unknown group' });
    const active = leader !== undefined && (completed !== undefined || leader[1] !== instance) ? [] : live;
    yield* active.length > 0 && !unchanged(previous, active) ? Effect.sync(() => attempt(() => publish('members', active), 'ENOENT')) : Effect.void;
    return active;
});

const signalGroup = (job: Supervision, signal?: ChildProcess.Signal) =>
    Effect.map(
        observe(job),
        (members) =>
            members.length > 0 &&
            (signal === undefined
                ? attempt(
                      () => {
                          linkSync('receipt', 'stop');
                          return send(job.pid, 'SIGTERM');
                      },
                      'EEXIST',
                      'ENOENT',
                  )
                : send(job.pid, signal)),
    );

const release = Effect.fnUntraced(function* (job: Supervision, request: typeof Supervision.Request.cases.Stop.Type | typeof Supervision.Request.cases.Release.Type) {
    const { folder } = job;
    const drain = Effect.andThen(wait(job), Effect.repeat(observe(job), { until: Array.isReadonlyArrayEmpty, schedule: Schedule.spaced('50 millis') }));
    yield* 'grace' in request ? Effect.andThen(signalGroup(job), Effect.timeoutOrElse(drain, { duration: request.grace, orElse: () => Effect.andThen(signalGroup(job, 'SIGKILL'), drain) })) : drain;
    const remove = attempt(() => {
        const held = lstatSync('.', { bigint: true });
        const target = lstatSync(folder, { bigint: true });
        renameSync('receipt', 'released');
        return target.ino === held.ino && target.dev === held.dev;
    }, 'ENOENT');
    yield* remove === true ? Effect.sync(() => rmSync(folder, { recursive: true, force: true })) : Effect.void;
    return '';
});

const attach = Effect.fnUntraced(function* (request: Exclude<typeof Supervision.Request.Type, typeof Supervision.Request.cases.Start.Type>) {
    const record = attempt(() => {
        process.chdir(request.process.folder);
        return read('receipt');
    }, 'ENOENT');
    const job = record === undefined ? undefined : yield* decodeJob(record);
    return yield* job?.matches(request.process) === true
        ? Match.value(request).pipe(
              Match.tags({ Wait: () => Effect.map(wait(job), (result) => encode(result ?? null)), Signal: ({ signal }) => Effect.as(signalGroup(job, signal), '') }),
              Match.orElse((action) => release(job, action)),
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
const detach = (input: string) =>
    Effect.callback<string, Cause.UnknownError>((resume) => {
        const owner = fork(import.meta.filename, { detached: true, execArgv: [], stdio: 'ignore' });
        const fail = (reason: unknown) => resume(Effect.fail(new Cause.UnknownError(reason)));
        owner
            .once('error', fail)
            .once('disconnect', () => fail({ code: 'supervisor disconnected' }))
            .once('message', (reply: unknown) => {
                owner.unref();
                owner.channel?.unref();
                resume(Predicate.isString(reply) ? Effect.succeed(reply) : Effect.fail(new Cause.UnknownError(reply)));
            });
        owner.send(input);
    });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const program = Effect.gen(function* () {
    const child = process.send !== undefined;
    const input = yield* child
        ? Effect.map(
              Effect.promise((signal) => once(process, 'message', { signal })),
              ([message]) => String(message),
          )
        : Effect.promise(() => text(process.stdin));
    const request = yield* decodeRequest(input);
    return yield* child
        ? Supervision.Request.matchOrElse(request, { Start: launch }, (job) => Effect.flatMap(attach(job), respond))
        : Effect.map(
              Supervision.Request.matchOrElse(request, { Signal: attach, Wait: attach }, () => detach(input)),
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
