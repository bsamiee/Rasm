import { execFileSync, fork, spawn } from 'node:child_process';
import { once } from 'node:events';
import { closeSync, lstatSync, mkdirSync, openSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { createConnection, createServer, type Socket } from 'node:net';
import { dirname, resolve } from 'node:path';
import { text } from 'node:stream/consumers';
import { convertProcessSignalToExitCode } from 'node:util';
import { Cause, Clock, DateTime, Deferred, Duration, Effect, Exit, Function, Match, Predicate, Record, Result, Schedule, Schema, Struct, UndefinedOr } from 'effect';
import { processStat } from '#/process-stat';
import { Supervision } from '#/supervision';

// --- [VALUES] --------------------------------------------------------------------------

const ROW = /^\s*(?<pid>\d+)\s+(?<group>\d+)\s+(?<session>\S+)\s+(?<state>\S+)\s+(?<start>\S.*)$/v;
const EXIT = 'exit';
const DEAD = /^[XZx]/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Instance = Schema.Struct({ pid: Schema.Int, instance: Schema.String });
const Job = Schema.Struct({ ...Supervision.cases.Wait.fields.process.fields, owner: Instance, session: Schema.optionalKey(Schema.String) });
const Status = Schema.Struct({ code: Schema.Int, end: Schema.Finite, members: Schema.optionalKey(Schema.Array(Instance)) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeJob = Schema.decodeEffect(Schema.fromJsonString(Job));
const decodeStatus = Schema.decodeSync(Schema.fromJsonString(Status));
const decodeRequest = Schema.decodeUnknownEffect(Schema.fromJsonString(Supervision));
const decodeRow = Schema.decodeUnknownSync(Schema.Struct({ ...Struct.Record(['pid', 'group'], Schema.FiniteFromString), ...Struct.Record(['state', 'session'], Schema.NonEmptyString), start: Schema.DateTimeUtcFromString }));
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
const status = () => UndefinedOr.map(read('status'), decodeStatus);
const publish = (file: string, record: object) => {
    const bytes = encode(record);
    writeFileSync(`${file}.part`, bytes);
    renameSync(`${file}.part`, file);
    return bytes;
};

// --- [PROCESS_GROUPS]

const linux = (target?: number) => {
    const boot = readFileSync('/proc/sys/kernel/random/boot_id', 'utf-8').trim();
    const pids = target === undefined ? readdirSync('/proc').filter((name) => /^\d+$/v.test(name)) : [`${target}`];
    return pids
        .values()
        .map((pid) =>
            UndefinedOr.map(read(`/proc/${pid}/stat`), (stat) => {
                const row = Result.getOrThrow(processStat(stat));
                return { ...Struct.pick(row, ['pid', 'group', 'session', 'state']), instance: `${boot}:${row.start}` };
            }),
        )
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
const send = (pid: number, signal: (typeof Supervision.cases.Signal.Type)['signal'] | 0) => attempt(() => process.kill(-pid, signal), 'ESRCH');
const group = (pid: number, session?: string) =>
    send(pid, 0) === true
        ? processes()
              .filter((row) => row.group === pid && (session === undefined || row.session === session) && !DEAD.test(row.state))
              .map(Struct.pick(['pid', 'instance']))
              .toArray()
        : [];

// --- [LAUNCH]

const launch = Effect.fnUntraced(function* ({ command, args, folder, cwd, extendEnv, env }: typeof Supervision.cases.Start.Type) {
    const directory = realpathSync(cwd ?? process.cwd());
    const root = resolve(directory, folder);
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
        yield* Effect.promise((signal) => once(server.listen(EXIT), 'listening', { signal }));
        const owner = yield* Effect.fromNullishOr(find(process.pid));
        const start = yield* Clock.currentTimeMillis;
        const pid = yield* Effect.callback<number, Cause.UnknownError>((resume) => {
            using logs = new DisposableStack();
            const capture = (path: string) => logs.adopt(openSync(path, 'wx'), closeSync);
            const child = spawn(command, args, { cwd: directory, env: Record.filter({ ...(extendEnv && process.env), ...env }, Predicate.isString), detached: true, stdio: ['ignore', capture('stdout'), capture('stderr')] });
            child
                .once('error', (error) => resume(Effect.fail(new Cause.UnknownError(error))))
                .once('spawn', () => resume(Effect.orDie(Effect.fromNullishOr(child.pid))))
                .once('exit', (code, signal) => {
                    Deferred.doneUnsafe(exited, signal === null ? Effect.orDie(Effect.fromNullishOr(code)) : Effect.succeed(convertProcessSignalToExitCode(signal)));
                });
        });
        return yield* Effect.sync(() => {
            const leader = find(pid);
            const receipt = { folder: root, pid, start, instance: leader?.instance };
            const session = leader?.session;
            const reply = encode(receipt);
            publish('receipt', { ...receipt, owner: Struct.pick(owner, ['pid', 'instance']), session });
            return { pid, session, reply };
        }).pipe(Effect.onError(() => Effect.sync(() => send(pid, 'SIGKILL'))));
    }).pipe(Effect.onError(() => Effect.sync(() => rmSync(root, { recursive: true, force: true }))));
    return yield* Effect.gen(function* () {
        const { pid, session, reply } = yield* worker;
        yield* Effect.ignore(respond(reply));
        const code = yield* Deferred.await(exited);
        const end = yield* Clock.currentTimeMillis;
        const members = Result.getOrUndefined(Result.try(() => group(pid, session)));
        return publish('status', { code, end, members });
    }).pipe(
        Effect.onExit((exit) =>
            Effect.sync(() => {
                server.close();
                waiters.forEach((socket) => {
                    socket.end(Exit.match(exit, { onFailure: () => '', onSuccess: (value) => value }));
                });
            }),
        ),
    );
});

// --- [REATTACHMENT]

const same = Schema.toEquivalence(Instance);
const wait = Effect.fnUntraced(function* ({ owner }: typeof Job.Type) {
    const record =
        read('status') ??
        (yield* Effect.tryPromise({ try: () => text(createConnection(EXIT)), catch: (cause) => new Cause.UnknownError(cause) }).pipe(
            Effect.catchIf(
                ({ cause }) => hasCode(cause, 'ENOENT', 'ECONNREFUSED', 'ECONNRESET'),
                () => Effect.succeed(''),
            ),
        ));
    const parent = record === '' ? find(owner.pid) : undefined;
    const result = record === '' ? status() : decodeStatus(record);
    return yield* result === undefined && parent !== undefined && !DEAD.test(parent.state) && same(parent, owner) && read('receipt') !== undefined ? Effect.fail(new Cause.UnknownError({ code: 'exit unavailable' })) : Effect.succeed(result);
});

const running = Effect.fnUntraced(function* (job: typeof Job.Type) {
    const { pid, session, instance } = job;
    const completed = status();
    const leader = find(pid);
    return leader !== undefined && !DEAD.test(leader.state)
        ? completed === undefined && leader.group === pid && leader.session === session && leader.instance === instance
        : yield* (completed === undefined ? wait(job) : Effect.succeed(completed)).pipe(
              Effect.map((result) => {
                  const members = group(pid, session);
                  return { members, live: members.some((row) => result?.members?.some((member) => same(row, member))) };
              }),
              Effect.filterOrFail(
                  ({ live, members }) => live || members.length === 0,
                  () => new Cause.UnknownError({ code: 'unknown group' }),
              ),
              Effect.map(Struct.get('live')),
          );
});

const release = Effect.fnUntraced(function* (job: typeof Job.Type, request: typeof Supervision.cases.Stop.Type | typeof Supervision.cases.Release.Type) {
    const { folder, pid } = job;
    const deadline = request._tag === 'Stop' && request.grace !== undefined ? (yield* Clock.currentTimeNanos) + Duration.toNanosUnsafe(request.grace) : undefined;
    yield* request._tag === 'Release'
        ? wait(job)
        : Effect.map(
              running(job),
              (live) =>
                  live &&
                  attempt(
                      () => {
                          writeFileSync('stop', encode({ grace: request.grace }), { flag: 'wx' });
                          return send(pid, 'SIGTERM');
                      },
                      'EEXIST',
                      'ENOENT',
                  ),
          );
    const observe = Effect.tap(running(job), (live) => Effect.map(Clock.currentTimeNanos, (now) => live && deadline !== undefined && now >= deadline && send(pid, 'SIGKILL')));
    yield* Effect.repeat(observe, { while: (live) => live, schedule: Schedule.spaced('50 millis') });
    const remove = attempt(() => {
        const held = lstatSync('.');
        const target = lstatSync(folder);
        renameSync('receipt', 'released');
        return target.ino === held.ino && target.dev === held.dev;
    }, 'ENOENT');
    yield* remove === true ? Effect.sync(() => rmSync(folder, { recursive: true, force: true })) : Effect.void;
    return '';
});

const attach = Effect.fnUntraced(function* (request: Exclude<typeof Supervision.Type, typeof Supervision.cases.Start.Type>) {
    const { pid, folder, instance, start } = request.process;
    const record = attempt(() => {
        process.chdir(folder);
        return read('receipt');
    }, 'ENOENT');
    const job = record === undefined ? undefined : yield* decodeJob(record);
    const matches = job !== undefined && pid > 1 && pid === job.pid && folder === job.folder && (instance === undefined ? DateTime.Equivalence(start, job.start) : instance === job.instance);
    const absent = request._tag === 'Wait' ? 'null' : '';
    return yield* matches
        ? Match.value(request).pipe(
              Match.tag('Wait', () => Effect.map(wait(job), (result) => encode(result ?? null))),
              Match.tag('Signal', ({ signal }) =>
                  Effect.as(
                      Effect.map(running(job), (live) => live && send(pid, signal)),
                      '',
                  ),
              ),
              Match.orElse((action) => release(job, action)),
          )
        : Effect.succeed(absent);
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
        ? Supervision.matchOrElse(request, { Start: launch }, (job) => Effect.flatMap(attach(job), respond))
        : Effect.map(
              Supervision.matchOrElse(request, { Signal: attach, Wait: attach }, () => detach(input)),
              (reply) => process.stdout.write(reply),
          );
});

await Effect.runPromise(
    program.pipe(
        Effect.catchCause((cause) => {
            const failure = Cause.squash(cause);
            const error = Cause.isUnknownError(failure) ? failure.cause : failure;
            const message = diagnostic(error);
            process.exitCode = 1;
            return process.connected ? Effect.ignore(respond({ code: message })) : Effect.sync(() => process.stderr.write(message));
        }),
    ),
);
