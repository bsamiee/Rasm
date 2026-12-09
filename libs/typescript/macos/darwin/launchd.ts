import { closeSync } from 'node:fs';
import { constants } from 'node:os';
import { dirname, extname, isAbsolute, join } from 'node:path';
import process from 'node:process';
import { Format } from '@rasm/format/format';
import { Array, ConfigProvider, Context, Duration, Effect, Exit, FileSystem, flow, Function, Layer, Match, Option, PlatformError, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { Host } from 'effect/net';
import { Ffi } from '#/ffi';
import { CoreFoundation } from '#/frameworks/core-foundation';
import { sdk } from '#/sdk';

// --- [MODELS] --------------------------------------------------------------------------

const Info = Schema.Struct({
    identifier: Schema.String,
    version: Schema.String,
}).pipe(Schema.encodeKeys({ identifier: sdk.strings.CFBundle.kCFBundleIdentifierKey, version: 'CFBundleShortVersionString' }));
class Agent extends Schema.Opaque<Agent>()(
    Schema.Struct({
        label: Schema.OptionFromOptionalKey(Schema.String),
        bundleProgram: Schema.OptionFromOptionalKey(Schema.String),
        program: Schema.OptionFromOptionalKey(Schema.String),
        programArguments: Schema.String.pipe(Schema.Array, Schema.OptionFromOptionalKey),
        exitTimeout: Schema.OptionFromOptionalKey(Schema.Int),
        sockets: Schema.OptionFromOptionalKey(
            Schema.Record(
                Schema.String,
                Schema.ArrayEnsure(
                    Schema.Struct({
                        host: Schema.OptionFromOptionalKey(Schema.String),
                        port: Schema.OptionFromOptionalKey(Schema.Union([Schema.Int, Schema.String])),
                        path: Schema.OptionFromOptionalKey(Schema.String),
                    }).pipe(Schema.encodeKeys({ host: sdk.strings.launchd.LAUNCH_JOBSOCKETKEY_NODENAME, port: sdk.strings.launchd.LAUNCH_JOBSOCKETKEY_SERVICENAME, path: sdk.strings.launchd.LAUNCH_JOBSOCKETKEY_PATHNAME })),
                ),
            ),
        ),
    }).pipe(
        Schema.encodeKeys({
            label: sdk.strings.launchd.LAUNCH_JOBKEY_LABEL,
            bundleProgram: sdk.strings.launchd.LAUNCH_JOBKEY_BUNDLEPROGRAM,
            program: sdk.strings.launchd.LAUNCH_JOBKEY_PROGRAM,
            programArguments: sdk.strings.launchd.LAUNCH_JOBKEY_PROGRAMARGUMENTS,
            exitTimeout: sdk.strings.launchd.LAUNCH_JOBKEY_EXITTIMEOUT,
            sockets: sdk.strings.launchd.LAUNCH_JOBKEY_SOCKETS,
        }),
    ),
) {}

// --- [SERVICES] ------------------------------------------------------------------------

class Launchd extends Context.Service<Launchd>()('@rasm/darwin/launchd', {
    make: Effect.gen(function* () {
        const [{ ffi, functions, failPosix }, cf, files] = yield* Effect.all([Ffi, CoreFoundation, FileSystem.FileSystem]);
        const failInvalid = ({ method, pathOrDescriptor, description, cause }: { readonly method: string; readonly pathOrDescriptor: string; readonly description: string; readonly cause?: unknown }): PlatformError.PlatformError =>
            PlatformError.systemError({ _tag: 'InvalidData', module: Launchd.key, method, pathOrDescriptor, description, ...(cause === undefined ? {} : { cause }) });
        const failNotFound = (method: string, pathOrDescriptor: string, description: string): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'NotFound', module: Launchd.key, method, pathOrDescriptor, description });
        const activateSocket = (name: string) =>
            Effect.fromResult(
                Result.liftPredicate(
                    name,
                    (held) => !held.includes('\0'),
                    (): PlatformError.PlatformError => PlatformError.badArgument({ module: Launchd.key, method: 'activateSocket', description: 'socket name contains NUL byte' }),
                ),
            ).pipe(
                Effect.flatMap((held) =>
                    Effect.suspend(() => {
                        using stack = new DisposableStack();
                        const listed = new BigUint64Array(1);
                        const count = new BigUint64Array(1);
                        const code = functions.launch_activate_socket(held, listed, count);
                        const sockets = Option.liftPredicate(listed[0] ?? 0n, Predicate.isTruthy).pipe(
                            Option.map((pointer) => Array.fromIterable(new Int32Array(ffi.toArrayBuffer(stack.adopt(pointer, functions.free), Number(count[0]) * Int32Array.BYTES_PER_ELEMENT)))),
                            Option.getOrElse(Array.empty<number>),
                        );
                        return Effect.succeed(Option.liftPredicate(sockets, () => code === 0)).pipe(
                            Effect.filterOrFail(
                                () => code === 0 || code === constants.errno.ESRCH,
                                (): PlatformError.PlatformError => failPosix({ module: Launchd.key, method: 'activateSocket', syscall: functions.launch_activate_socket.name, pathOrDescriptor: held }, code),
                            ),
                        );
                    }),
                ),
            );
        const { _PATH_STDPATH } = sdk.strings.paths;
        const execPath = yield* files.realPath(process.execPath);
        const job = yield* Effect.findFirstFilter(
            Array.unfold(execPath, (path) =>
                Option.map(
                    Option.liftPredicate(dirname(path), (parent) => parent !== path),
                    (parent) => [parent, parent] as const,
                ),
            ),
            Effect.fnUntraced(function* (ancestor: string) {
                const entries = yield* Effect.forEach(['LaunchAgents', 'LaunchDaemons'], (kind) =>
                    files
                        .readDirectory(join(ancestor, 'Contents', 'Library', kind))
                        .pipe(
                            Effect.catchReasons('PlatformError', { NotFound: () => Effect.succeed(Array.empty<string>()), BadResource: () => Effect.succeed(Array.empty<string>()) }),
                            Effect.map(Array.filterMap((file) => (extname(file) === '.plist' ? Result.succeed(join(ancestor, 'Contents', 'Library', kind, file)) : Result.failVoid))),
                        ),
                );
                return yield* Effect.filterMapEffect(
                    Array.flatten(entries),
                    Effect.fnUntraced(function* (plist: string) {
                        const agent = yield* files.readFile(plist).pipe(
                            Effect.flatMap(cf.decodePropertyList),
                            Effect.flatMap(Schema.decodeUnknownEffect(Agent)),
                            Effect.mapError((cause) => (PlatformError.isPlatformError(cause) ? cause : failInvalid({ method: 'make', pathOrDescriptor: plist, description: cause.message, cause }))),
                        );
                        const candidates = yield* Option.firstSomeOf([
                            agent.bundleProgram.pipe(
                                Option.filter(String.isNonEmpty),
                                Option.map((program) => [join(ancestor, program)]),
                            ),
                            Option.firstSomeOf(Array.map([agent.program, Option.flatMap(agent.programArguments, Array.head)], Option.filter(String.isNonEmpty))).pipe(
                                Option.map(
                                    Match.type<string>().pipe(
                                        Match.when(isAbsolute, (path) => [path]),
                                        Match.when(String.includes('/'), (relative) => [join('/', relative)]),
                                        Match.orElse((name) => Array.cartesianWith(_PATH_STDPATH.split(':'), [name], join)),
                                    ),
                                ),
                            ),
                        ]).pipe(
                            Effect.fromOption,
                            Effect.mapError(() => failInvalid({ method: 'make', pathOrDescriptor: plist, description: `${plist} names no program` })),
                        );
                        const installed = yield* Effect.findFirstFilter(candidates, (candidate) =>
                            files.realPath(candidate).pipe(Effect.map(Result.succeed), Effect.catchReasons('PlatformError', { NotFound: () => Effect.succeed(Result.failVoid), BadResource: () => Effect.succeed(Result.failVoid), PermissionDenied: () => Effect.succeed(Result.failVoid) })),
                        );
                        return Option.contains(installed, execPath) ? Result.succeed({ bundle: ancestor, plist, agent }) : Result.failVoid;
                    }),
                ).pipe(
                    Effect.filterOrFail(
                        (found) => found.length < 2,
                        (found) => failInvalid({ method: 'make', pathOrDescriptor: execPath, description: `launchd jobs ${new Format({}).list(Array.map(found, Struct.get('plist')))} each run ${execPath}`, cause: found }),
                    ),
                    Effect.map((found) => Result.fromOption(Array.head(found), Function.constVoid)),
                );
            }),
        );
        const { bundle, agent } = yield* Effect.fromOption(job, () => failNotFound('make', execPath, `no launchd job in a bundle enclosing ${execPath} runs it`));
        const contents = yield* cf.readBundle(bundle).pipe(Effect.flatMap(Effect.fromOption(() => failNotFound('make', bundle, `${bundle}: no bundle info`))));
        const info = yield* Schema.decodeUnknownEffect(Info)(contents.info).pipe(Effect.mapError((cause) => failInvalid({ method: 'make', pathOrDescriptor: bundle, description: cause.message, cause })));
        const sockets = Option.match(agent.sockets, { onNone: () => [], onSome: (groups) => Array.flatten(Record.values(groups)) });
        return {
            ...info,
            label: agent.label,
            executable: yield* Effect.fromOption(contents.executable, () => failNotFound('make', bundle, `${bundle}: no bundle executable`)),
            address: yield* Array.findFirst(sockets, (entry) => Option.all({ host: entry.host, port: Option.filter(entry.port, (port) => Predicate.isNumber(port) || /^(?:0|[1-9]\d*)$/u.test(port)).pipe(Option.map(Number)) })).pipe(
                Option.map((input) => Effect.fromResult(Host.hostPortFromInput(input)).pipe(Effect.mapError((cause) => failInvalid({ method: 'make', pathOrDescriptor: bundle, description: cause.message, cause })))),
                Effect.transposeOption,
            ),
            socketPaths: Array.getSomes(Array.map(sockets, Struct.get('path'))),
            descriptors: yield* agent.sockets.pipe(
                Option.map(Record.keys),
                Option.filter(Array.isReadonlyArrayNonEmpty<string>),
                Option.map(
                    Effect.forEach((name) =>
                        Effect.acquireRelease(activateSocket(name), (fds, exit) =>
                            Effect.forEach(
                                fds.pipe(
                                    Option.filter(() => Exit.isFailure(exit)),
                                    Option.getOrElse(Array.empty<number>),
                                ),
                                flow(Option.liftThrowable(closeSync), Effect.succeed),
                                { discard: true },
                            ),
                        ),
                    ),
                ),
                Option.map(Effect.flatMap((groups) => Effect.fromOption(Option.all(groups).pipe(Option.map(Array.flatten), Option.filter(Array.isReadonlyArrayNonEmpty<number>))))),
                Option.map(flow(Effect.scoped, Effect.catchNoSuchElement)),
                Effect.transposeOption,
                Effect.map(Option.flatten),
            ),
            activateSocket,
            exitTimeout: agent.exitTimeout.pipe(
                Option.filter((seconds) => seconds > 0),
                Option.map(Duration.seconds),
            ),
            preferences: ConfigProvider.make((path) => {
                const [keys, indices] = Array.span(path, Predicate.isString);
                return Effect.findFirstFilter(
                    Array.allocate(keys.length)
                        .keys()
                        .map((index) => keys.length - index),
                    (split) =>
                        cf.readPreference(info.identifier, keys.slice(0, split).join('.')).pipe(
                            Effect.flatMap(
                                Option.match({
                                    onNone: () => Effect.succeed(Result.failVoid),
                                    onSome: (value) =>
                                        ConfigProvider.fromUnknown(value)
                                            .load([...keys.slice(split), ...indices])
                                            .pipe(Effect.map((node) => Result.fromOption(Option.fromUndefinedOr(node), Function.constVoid))),
                                }),
                            ),
                        ),
                ).pipe(Effect.map(Option.getOrUndefined));
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide([CoreFoundation.layer, Ffi.layer]));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Launchd };
