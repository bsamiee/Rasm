import { constants } from 'node:os';
import { dirname, extname, join } from 'node:path';
import process from 'node:process';
import { Array, Cause, ConfigProvider, Context, Duration, Effect, FileSystem, flow, Layer, Match, Option, type PlatformError, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Host } from 'effect/net';
import { CoreFoundation } from '#/core-foundation';
import { DarwinFfi } from '#/ffi';

// --- [MODELS] --------------------------------------------------------------------------

const Info = Schema.Struct({ CFBundleIdentifier: Schema.String, CFBundleShortVersionString: Schema.String });
const Agent = Schema.Struct({
    BundleProgram: Schema.optionalKey(Schema.String),
    Program: Schema.optionalKey(Schema.String),
    ProgramArguments: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    ExitTimeOut: Schema.optionalKey(Schema.Int),
    Sockets: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ SockNodeName: Schema.String, SockServiceName: Schema.Int }))),
});

// --- [SERVICES] ------------------------------------------------------------------------

class Job extends Context.Service<Job>()('@rasm/darwin/launchd/Job', {
    make: Effect.gen(function* () {
        const [{ ffi, native, refused }, cf, files] = yield* Effect.all([DarwinFfi, CoreFoundation, FileSystem.FileSystem]);
        const activateSocket = (name: string) =>
            Effect.suspend(() => {
                const slots = new BigUint64Array(2);
                return Match.value(native.launch_activate_socket(name, slots, slots.subarray(1))).pipe(
                    Match.when(0, () => {
                        using stack = new DisposableStack();
                        const [listed = 0n, count = 0n] = slots;
                        const fds = stack.adopt(listed, native.free);
                        return Effect.succeedSome(fds === 0n || count === 0n ? [] : Array.fromIterable(new Int32Array(ffi.toArrayBuffer(fds, Number(count) * Int32Array.BYTES_PER_ELEMENT))));
                    }),
                    Match.when(constants.errno.ESRCH, () => Effect.succeedNone),
                    Match.orElse((code): PlatformError.PlatformError => refused({ module: Job.key, method: 'activateSocket', syscall: 'launch_activate_socket', pathOrDescriptor: name }, code)),
                );
            });
        const bundles = Array.unfold(process.execPath, (path) => (path === dirname(path) ? Option.none() : Option.some([dirname(path), dirname(path)] as const)));
        const folders = Array.flatMap(bundles, (bundle) => Array.map(['LaunchAgents', 'LaunchDaemons'], (kind) => ({ bundle, folder: join(bundle, 'Contents', 'Library', kind) })));
        const plists = yield* Effect.forEach(folders, ({ bundle, folder }) =>
            files.readDirectory(folder).pipe(
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
                Effect.map(Array.filterMap((file) => (extname(file) === '.plist' ? Result.succeed({ bundle, plist: join(folder, file) }) : Result.failVoid))),
            ),
        ).pipe(Effect.map(Array.flatten));
        const declares = Effect.fnUntraced(function* ({ bundle, plist }: (typeof plists)[number]) {
            const agent = yield* files.readFile(plist).pipe(Effect.flatMap(cf.decodePropertyList), Effect.flatMap(Schema.decodeUnknownEffect(Agent)));
            const program = yield* Effect.fromNullishOr(agent.BundleProgram === undefined ? (agent.Program ?? agent.ProgramArguments?.[0]) : join(bundle, agent.BundleProgram)).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`${plist} names no program`)));
            const installed = yield* files.realPath(program).pipe(
                Effect.asSome,
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
            );
            return Option.contains(installed, process.execPath) ? Result.succeed({ bundle, plist, agent }) : Result.failVoid;
        });
        const job = yield* Effect.findFirstFilter(
            Record.values(Array.groupBy(plists, ({ bundle }) => bundle)),
            Effect.fnUntraced(function* (group: Array.NonEmptyReadonlyArray<(typeof plists)[number]>) {
                const running = yield* Effect.filterMapEffect(group, declares);
                if (Predicate.isTupleOf(running, 1)) {
                    return Result.succeed(running[0]);
                }
                return Array.isReadonlyArrayNonEmpty(running) ? yield* new Cause.UnknownError(running, `launchd jobs ${new Intl.ListFormat(undefined).format(Array.map(running, Struct.get('plist')))} each run ${process.execPath}`) : Result.failVoid;
            }),
        );
        const { bundle: location, agent } = yield* Option.match(job, {
            onNone: () => new Cause.NoSuchElementError(`no launchd job in a bundle enclosing ${process.execPath} runs it`),
            onSome: Effect.succeed,
        });
        const { info: declared, executable } = yield* cf.readBundle(location).pipe(Effect.flatMap(Effect.fromOption(() => new Cause.NoSuchElementError(`${location}: no bundle executable`))));
        const info = yield* Schema.decodeUnknownEffect(Info)(declared);
        const sockets = Option.fromUndefinedOr(agent.Sockets);
        const address = yield* sockets.pipe(
            Option.flatMap(flow(Record.values, Array.head)),
            Option.map(({ SockNodeName, SockServiceName }) => Effect.fromResult(Host.hostPortFromInput({ host: SockNodeName, port: SockServiceName }))),
            Effect.transposeOption,
        );
        const descriptors = yield* sockets.pipe(
            Option.map((listeners) => Effect.forEach(Record.keys(listeners), activateSocket)),
            Effect.transposeOption,
            Effect.map(Option.flatMap((answers) => Option.map(Option.all(answers), Array.flatten))),
        );
        const exitTimeout = Option.fromUndefinedOr(agent.ExitTimeOut).pipe(
            Option.filter((seconds) => seconds > 0),
            Option.map(Duration.seconds),
        );
        const preferences = ConfigProvider.make((path) => {
            const [keys, indices] = Array.span(path, Predicate.isString);
            return cf.readPreference(info.CFBundleIdentifier, keys.join('.')).pipe(Effect.flatMap((found) => found.pipe(Option.getOrUndefined, ConfigProvider.fromUnknown).load(indices)));
        });
        return { identifier: info.CFBundleIdentifier, version: info.CFBundleShortVersionString, executable, address, descriptors, exitTimeout, preferences };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(Layer.merge(CoreFoundation.layer, DarwinFfi.layer)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Job };
