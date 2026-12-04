import { closeSync } from 'node:fs';
import { constants } from 'node:os';
import { dirname, extname, isAbsolute, join } from 'node:path';
import process from 'node:process';
import { Array, Cause, ConfigProvider, Context, Duration, Effect, Exit, FileSystem, flow, Layer, Option, type PlatformError, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Host } from 'effect/net';
import { CoreFoundation } from '#/core-foundation';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONJUNCTION = new Intl.ListFormat(undefined);
const DECIMAL_INT = /^(?:0|[1-9]\d*)$/u;
const STANDARD_PATHS = ['/usr/bin', '/bin', '/usr/sbin', '/sbin'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Info = Schema.Struct({
    identifier: Schema.String,
    version: Schema.String,
}).pipe(Schema.encodeKeys({ identifier: sdk.strings.CFBundle.kCFBundleIdentifierKey, version: 'CFBundleShortVersionString' }));
const SocketEntry = Schema.Struct({
    host: Schema.OptionFromOptionalKey(Schema.String),
    port: Schema.OptionFromOptionalKey(Schema.Union([Schema.Int, Schema.String])),
}).pipe(Schema.encodeKeys({ host: sdk.strings.launchd.LAUNCH_JOBSOCKETKEY_NODENAME, port: sdk.strings.launchd.LAUNCH_JOBSOCKETKEY_SERVICENAME }));
const Agent = Schema.Struct({
    bundleProgram: Schema.OptionFromOptionalKey(Schema.String),
    program: Schema.OptionFromOptionalKey(Schema.String),
    programArguments: Schema.String.pipe(Schema.Array, Schema.OptionFromOptionalKey),
    exitTimeout: Schema.OptionFromOptionalKey(Schema.Int),
    sockets: Schema.OptionFromOptionalKey(Schema.Record(Schema.String, Schema.ArrayEnsure(SocketEntry))),
}).pipe(
    Schema.encodeKeys({
        bundleProgram: sdk.strings.launchd.LAUNCH_JOBKEY_BUNDLEPROGRAM,
        program: sdk.strings.launchd.LAUNCH_JOBKEY_PROGRAM,
        programArguments: sdk.strings.launchd.LAUNCH_JOBKEY_PROGRAMARGUMENTS,
        exitTimeout: sdk.strings.launchd.LAUNCH_JOBKEY_EXITTIMEOUT,
        sockets: sdk.strings.launchd.LAUNCH_JOBKEY_SOCKETS,
    }),
);

// --- [SERVICES] ------------------------------------------------------------------------

class Job extends Context.Service<Job>()('@rasm/darwin/launchd/Job', {
    make: Effect.gen(function* () {
        const [{ ffi, native, failPosix }, cf, files] = yield* Effect.all([Ffi, CoreFoundation, FileSystem.FileSystem]);
        const activateSocket = (name: string): Effect.Effect<Option.Option<readonly number[]>, PlatformError.PlatformError> =>
            Effect.suspend(() => {
                const slots = new BigUint64Array(2);
                const code = native.launch_activate_socket(name, slots, slots.subarray(1));
                if (code === constants.errno.ESRCH) {
                    return Effect.succeedNone;
                }
                if (code !== 0) {
                    return failPosix({ module: Job.key, method: 'activateSocket', syscall: 'launch_activate_socket', pathOrDescriptor: name }, code);
                }
                using stack = new DisposableStack();
                const [listed = 0n, count = 0n] = slots;
                const fds = listed === 0n ? 0n : stack.adopt(listed, native.free);
                return Effect.succeedSome<readonly number[]>(fds === 0n || count === 0n ? [] : Array.fromIterable(new Int32Array(ffi.toArrayBuffer(fds, Number(count) * Int32Array.BYTES_PER_ELEMENT))));
            });
        const execPath = yield* files.realPath(process.execPath);
        const bundles = Array.unfold(execPath, (path) => (path === dirname(path) ? Option.none() : Option.some([dirname(path), dirname(path)] as const)));
        const readPlistDir = (bundle: string, folder: string) =>
            files.readDirectory(folder).pipe(
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
                Effect.catchReason('PlatformError', 'BadResource', () => Effect.succeed(Array.empty<string>())),
                Effect.map(Array.filterMap((file) => (extname(file) === '.plist' ? Result.succeed({ bundle, plist: join(folder, file) }) : Result.failVoid))),
            );
        const resolveRealPath = (candidate: string) =>
            files.realPath(candidate).pipe(
                Effect.map(Result.succeed),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
                Effect.catchReason('PlatformError', 'BadResource', () => Effect.succeed(Result.failVoid)),
                Effect.catchReason('PlatformError', 'PermissionDenied', () => Effect.succeed(Result.failVoid)),
            );
        const declares = Effect.fnUntraced(function* ({ bundle, plist }: { readonly bundle: string; readonly plist: string }) {
            const agent = yield* files.readFile(plist).pipe(Effect.flatMap(cf.decodePropertyList), Effect.flatMap(Schema.decodeUnknownEffect(Agent)));
            const declared = Option.firstSomeOf([agent.bundleProgram, agent.program, Option.flatMap(agent.programArguments, Array.head)]);
            if (Option.isNone(declared)) {
                return yield* new Cause.NoSuchElementError(`${plist} names no program`);
            }
            const installed = yield* Effect.findFirstFilter(resolveCandidates(bundle, agent), resolveRealPath);
            return Option.contains(installed, execPath) ? Result.succeed({ bundle, plist, agent }) : Result.failVoid;
        });
        const job = yield* Effect.findFirstFilter(
            bundles,
            Effect.fnUntraced(function* (bundle: string) {
                const entries = yield* Effect.forEach(['LaunchAgents', 'LaunchDaemons'], (kind) => readPlistDir(bundle, join(bundle, 'Contents', 'Library', kind))).pipe(Effect.map(Array.flatten));
                const running = yield* Effect.filterMapEffect(entries, declares);
                if (Predicate.isTupleOf(running, 1)) {
                    return Result.succeed(running[0]);
                }
                return Array.isReadonlyArrayNonEmpty(running) ? yield* new Cause.UnknownError(running, `launchd jobs ${CONJUNCTION.format(Array.map(running, Struct.get('plist')))} each run ${execPath}`) : Result.failVoid;
            }),
        );
        const { bundle: location, agent } = yield* Effect.fromOption(job, () => new Cause.NoSuchElementError(`no launchd job in a bundle enclosing ${execPath} runs it`));
        const { info: declared, executable } = yield* cf.readBundle(location).pipe(Effect.flatMap(Effect.fromOption(() => new Cause.NoSuchElementError(`${location}: no bundle executable`))));
        const info = yield* Schema.decodeUnknownEffect(Info)(declared);
        const address = yield* agent.sockets.pipe(
            Option.flatMap(flow(Record.values, Array.flatten, Array.findFirst(extractHostPort))),
            Option.map((input) => Effect.fromResult(Host.hostPortFromInput(input))),
            Effect.transposeOption,
        );
        const activateAll = (names: readonly string[]) => Effect.scoped(Effect.forEach(names, (name) => Effect.acquireRelease(activateSocket(name), releaseOnFailure)));
        const descriptors = yield* agent.sockets.pipe(Option.map(Record.keys), Option.filter(Array.isReadonlyArrayNonEmpty<string>), Option.map(activateAll), Effect.transposeOption, Effect.map(Option.flatMap(flow(Option.all, Option.map(Array.flatten), Option.filter(Array.isReadonlyArrayNonEmpty<number>)))));
        const exitTimeout = agent.exitTimeout.pipe(
            Option.filter((seconds) => seconds > 0),
            Option.map(Duration.seconds),
        );
        const preferences = ConfigProvider.make(
            Effect.fnUntraced(function* (path) {
                const [keys, indices] = Array.span(path, Predicate.isString);
                const found =
                    keys.length === 0
                        ? Option.none()
                        : yield* Effect.findFirstFilter(
                              Array.range(1, keys.length).toReversed(),
                              Effect.fnUntraced(function* (split: number) {
                                  const value = yield* cf.readPreference(info.identifier, keys.slice(0, split).join('.'));
                                  if (Option.isNone(value)) {
                                      return Result.failVoid;
                                  }
                                  const node = yield* ConfigProvider.fromUnknown(value.value).load([...keys.slice(split), ...indices]);
                                  return node === undefined ? Result.failVoid : Result.succeed(node);
                              }),
                          );
                return Option.getOrUndefined(found);
            }),
        );
        return { identifier: info.identifier, version: info.version, executable, address, descriptors, exitTimeout, preferences };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide([CoreFoundation.layer, Ffi.layer]));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const parsePort = (port: number | string): Option.Option<number> => {
    if (Predicate.isNumber(port)) {
        return Option.some(port);
    }
    return DECIMAL_INT.test(port) ? Option.some(Number(port)) : Option.none();
};
const extractHostPort = (entry: typeof SocketEntry.Type) => {
    if (Option.isNone(entry.host) || Option.isNone(entry.port)) {
        return Option.none();
    }
    const { value: host } = entry.host;
    return Option.map(parsePort(entry.port.value), (port) => ({ host, port }));
};
const resolveCandidates = (bundle: string, agent: typeof Agent.Type): readonly string[] => {
    if (Option.isSome(agent.bundleProgram)) {
        return [join(bundle, agent.bundleProgram.value)];
    }
    if (Option.isSome(agent.program)) {
        return isAbsolute(agent.program.value) ? [agent.program.value] : [];
    }
    const first = Option.flatMap(agent.programArguments, Array.head);
    if (Option.isNone(first) || first.value.length === 0) {
        return [];
    }
    if (isAbsolute(first.value)) {
        return [first.value];
    }
    return first.value.includes('/') ? [join('/', first.value)] : Array.map(STANDARD_PATHS, (dir) => join(dir, first.value));
};
const releaseOnFailure = (fds: Option.Option<readonly number[]>, exit: Exit.Exit<unknown, unknown>) =>
    Exit.isFailure(exit)
        ? Effect.sync(() => {
              if (Option.isSome(fds)) {
                  for (const fd of fds.value) {
                      closeSync(fd);
                  }
              }
          })
        : Effect.void;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Job };
