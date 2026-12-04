import { constants } from 'node:os';
import { extname, join, resolve } from 'node:path';
import process from 'node:process';
import { Array, Cause, ConfigProvider, Context, Duration, Effect, FileSystem, flow, Layer, Match, Option, Predicate, Record, Schema } from 'effect';
import { Host } from 'effect/net';
import { CoreFoundation } from '#/core-foundation';
import { DarwinFfi } from '#/ffi';

// --- [MODELS] --------------------------------------------------------------------------

const Info = Schema.Struct({ CFBundleIdentifier: Schema.String, CFBundleShortVersionString: Schema.String });
const Agent = Schema.Struct({
    BundleProgram: Schema.optionalKey(Schema.String),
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
                        const [listed = 0n, count = 0n] = slots;
                        try {
                            const fds = listed === 0n || count === 0n ? [] : Array.fromIterable(new Int32Array(ffi.toArrayBuffer(listed, Number(count) * Int32Array.BYTES_PER_ELEMENT)));
                            return Effect.succeedSome(fds);
                        } finally {
                            if (listed !== 0n) {
                                native.free(listed);
                            }
                        }
                    }),
                    Match.when(constants.errno.ESRCH, () => Effect.succeedNone),
                    Match.orElse((code) => refused(`launch_activate_socket ${name}`, code)),
                );
            });
        const location = resolve(process.execPath, '..', '..', '..');
        const { info: declared, executable } = yield* cf.bundle(location).pipe(Effect.flatMap(Effect.fromOption(() => new Cause.NoSuchElementError(`${location}: no bundle executable`))));
        const info = yield* Schema.decodeUnknownEffect(Info)(declared);
        const agents = join(location, 'Contents', 'Library', 'LaunchAgents');
        const agent = yield* files.readDirectory(agents).pipe(
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
            Effect.map(Array.filter((file) => extname(file) === '.plist')),
            Effect.flatMap(Effect.forEach((file) => files.readFile(join(agents, file)).pipe(Effect.flatMap(cf.propertyList), Effect.flatMap(Effect.fromOption(() => new Cause.NoSuchElementError(`${join(agents, file)}: no property list`))), Effect.flatMap(Schema.decodeUnknownEffect(Agent))))),
            Effect.map(Array.findFirst(({ BundleProgram }) => BundleProgram !== undefined && join(location, BundleProgram) === process.execPath)),
        );
        const sockets = Option.flatMapNullishOr(agent, ({ Sockets }) => Sockets);
        const address = yield* sockets.pipe(
            Option.flatMap(flow(Record.values, Array.head)),
            Option.map(({ SockNodeName, SockServiceName }) => Effect.fromResult(Host.hostPortFromInput({ host: SockNodeName, port: SockServiceName }))),
            Effect.transposeOption,
        );
        const descriptors = yield* sockets.pipe(
            Option.map((declaring) => Effect.forEach(Record.keys(declaring), activateSocket)),
            Effect.transposeOption,
            Effect.map(Option.flatMap((answers) => Option.map(Option.all(answers), Array.flatten))),
        );
        const exitTimeout = agent.pipe(
            Option.flatMapNullishOr(({ ExitTimeOut }) => ExitTimeOut),
            Option.filter((seconds) => seconds > 0),
            Option.map(Duration.seconds),
        );
        const preferences = ConfigProvider.make((path) => {
            const [keys, indices] = Array.span(path, Predicate.isString);
            return cf.preference(info.CFBundleIdentifier, keys.join('.')).pipe(Effect.flatMap((found) => found.pipe(Option.getOrUndefined, ConfigProvider.fromUnknown).load(indices)));
        });
        return { identifier: info.CFBundleIdentifier, version: info.CFBundleShortVersionString, executable, address, descriptors, exitTimeout, preferences };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(Layer.merge(CoreFoundation.layer, DarwinFfi.layer)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Job };
