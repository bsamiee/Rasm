import { closeSync } from 'node:fs';
import { userInfo } from 'node:os';
import { dirname, join } from 'node:path';
import process from 'node:process';
import { Format } from '@rasm/intl/format';
import { runProcess } from '@rasm/process/run';
import { Array, Context, Duration, Effect, FileSystem, flow, Function, Layer, Option, Predicate, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Host } from 'effect/net';
import { ChildProcessSpawner } from 'effect/process';
import { CoreFoundation } from '#/core-foundation';
import { Ffi } from '#/ffi';
import { Processes } from '#/processes';
import { sdk } from '#/sdk';

// --- [VALUES] --------------------------------------------------------------------------

const { CFBundle, launchd } = sdk.strings;
const { _PATH_STDPATH } = sdk.strings.paths;

// --- [TYPES] ---------------------------------------------------------------------------

const InfoPlist = Schema.Struct({ identifier: Schema.String, version: Schema.String }).pipe(Schema.encodeKeys({ identifier: CFBundle.kCFBundleIdentifierKey, version: 'CFBundleShortVersionString' }));
const IntegerFromString = Schema.FiniteFromString.check(Schema.isInt());
const Port = Schema.Union([Schema.Int, IntegerFromString, Schema.String]);

const LaunchdPlist = Schema.Struct({
    ...Struct.Record(['label', 'bundleProgram', 'program'], Schema.OptionFromOptionalKey(Schema.String)),
    programArguments: Schema.String.pipe(Schema.Array, Schema.OptionFromOptionalKey),
    exitTimeout: Schema.OptionFromOptionalKey(Schema.Int),
    sockets: Schema.Record(
        Schema.String,
        Schema.ArrayEnsure(
            Schema.Struct({ host: Schema.OptionFromOptionalKey(Schema.String), port: Schema.OptionFromOptionalKey(Port), path: Schema.OptionFromOptionalKey(Schema.String) }).pipe(
                Schema.encodeKeys({ host: launchd.LAUNCH_JOBSOCKETKEY_NODENAME, port: launchd.LAUNCH_JOBSOCKETKEY_SERVICENAME, path: launchd.LAUNCH_JOBSOCKETKEY_PATHNAME }),
            ),
        ),
    ).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
}).pipe(Schema.encodeKeys({ label: launchd.LAUNCH_JOBKEY_LABEL, bundleProgram: launchd.LAUNCH_JOBKEY_BUNDLEPROGRAM, program: launchd.LAUNCH_JOBKEY_PROGRAM, programArguments: launchd.LAUNCH_JOBKEY_PROGRAMARGUMENTS, exitTimeout: launchd.LAUNCH_JOBKEY_EXITTIMEOUT, sockets: launchd.LAUNCH_JOBKEY_SOCKETS }));

class Launchd extends Context.Service<Launchd>()('@rasm/darwin/launchd', {
    make: Effect.gen(function* () {
        const [{ ffi, functions, checkPosix }, cf, processes, files, spawner] = yield* Effect.all([Ffi, CoreFoundation, Processes, FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner]);
        const call = Ffi.describeCall(Launchd.key);
        const activate = Effect.fn('Launchd.activate')(
            function* (name: string) {
                const descriptors = new BigUint64Array(1);
                const count = new BigUint64Array(1);
                yield* checkPosix(call('activate', functions.launch_activate_socket, name), () => functions.launch_activate_socket(name, descriptors, count));
                using stack = new DisposableStack();
                return Option.map(Option.liftPredicate(descriptors[0] ?? 0n, Predicate.isTruthy), (pointer) => new Set(new Int32Array(ffi.toArrayBuffer(stack.adopt(pointer, functions.free), Number(count[0]) * Int32Array.BYTES_PER_ELEMENT, false))));
            },
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
            (open) => Effect.acquireRelease(open, (owned) => Effect.sync(() => Option.getOrUndefined(owned)?.forEach(closeSync))),
            Effect.map((descriptors) =>
                Option.map(descriptors, (owned) =>
                    owned
                        .values()
                        .map((fd) => ({
                            fd,
                            transfer: () => {
                                owned.delete(fd);
                            },
                        }))
                        .toArray(),
                ),
            ),
        );
        const jobs = Effect.fn('Launchd.jobs')(function* (bundle: string) {
            const plists = yield* files.glob('Contents/Library/Launch{Agents,Daemons}/*.plist', { root: bundle });
            return yield* Effect.forEach(
                plists,
                Effect.fnUntraced(function* (name) {
                    const plist = join(bundle, name);
                    const called = call('jobs', undefined, plist);
                    const job = yield* files.readFile(plist).pipe(
                        Effect.flatMap(cf.decodePropertyList),
                        Effect.flatMap((propertyList) => Effect.mapError(decodeLaunchdPlist(propertyList), (cause) => Ffi.invalidError(called, cause))),
                    );
                    const programs = yield* Option.firstSomeOf([
                        job.bundleProgram.pipe(
                            Option.filter(String.isNonEmpty),
                            Option.map((program) => [join(bundle, program)]),
                        ),
                        ...[job.program, Option.flatMap(job.programArguments, Array.head)].map(flow(Option.filter(String.isNonEmpty), Option.map(locate))),
                    ]).pipe(Effect.fromOption(() => Ffi.invalidError(called, `${plist} names no program`)));
                    return { ...job, plist, bundle, programs };
                }),
            );
        });
        const describe = Effect.fnUntraced(function* ({ bundle, label, exitTimeout, sockets }: Effect.Success<ReturnType<typeof jobs>>[number]) {
            const called = call('current', undefined, bundle);
            const toInvalidError = Effect.mapError((cause: Error) => Ffi.invalidError(called, cause));
            const contents = yield* Effect.flatMap(
                cf.readBundle(bundle),
                Effect.fromOption(() => Ffi.notFoundError(called, 'no bundle info')),
            );
            const info = yield* toInvalidError(decodeInfoPlist(contents.info));
            const services = yield* Effect.all(
                Record.map(sockets, (listeners, name) =>
                    Array.findFirst(listeners, ({ host, port }) => Option.all({ host, port: Option.filter(port, Predicate.isNumber) })).pipe(
                        Option.map(flow(Host.hostPortFromInput, Effect.fromResult, toInvalidError)),
                        Effect.transposeOption,
                        Effect.map((address) => ({ address, paths: Array.getSomes(listeners.map(Struct.get('path'))), activate: activate(name) })),
                    ),
                ),
            );
            const listeners = Record.values(services);
            return {
                ...info,
                label,
                executable: yield* Effect.fromOption(contents.executable, () => Ffi.notFoundError(called, 'no bundle executable')),
                exitTimeout: exitTimeout.pipe(
                    Option.filter((seconds) => seconds > 0),
                    Option.map(Duration.seconds),
                ),
                address: Array.findFirst(listeners, ({ address }) => address),
                socketPaths: listeners.flatMap(({ paths }) => paths),
                sockets: services,
                preferences: cf.preferences(info.identifier),
            };
        });
        const current = yield* Effect.cached(
            Effect.gen(function* () {
                const execPath = yield* files.realPath(process.execPath);
                const folders = Array.unfold(execPath, (child) => {
                    const parent = dirname(child);
                    return parent === child ? Option.none() : Option.some([parent, parent] as const);
                });
                const job = yield* Effect.findFirstFilter(folders, (bundle) =>
                    jobs(bundle).pipe(
                        Effect.flatMap(Effect.filter(({ programs }) => Effect.map(Effect.findFirstFilter(programs, flow(files.realPath, Effect.result)), Option.contains(execPath)))),
                        Effect.filterOrFail(
                            (running) => running.length < 2,
                            (running) => Ffi.invalidError(call('current', undefined, execPath), `launchd jobs ${new Format({ locales: 'en' }).list(running.map(Struct.get('plist')))} each run ${execPath}`),
                        ),
                        Effect.map((running) => Result.fromOption(Array.head(running), Function.constVoid)),
                    ),
                );
                return yield* Effect.transposeOption(Option.map(job, describe));
            }),
        );
        return {
            current,
            jobs,
            activate,
            start: Effect.fn('Launchd.start')(function* (label: string, { restart = false, domain = `gui/${userInfo().uid}` }: { readonly restart?: boolean | undefined; readonly domain?: string | undefined } = {}) {
                const called = call('start', { name: 'launchctl' }, label);
                const { text } = yield* runProcess(['launchctl', 'kickstart', ...(restart ? ['-k'] : []), '-p', `${domain}/${label}`]).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
                const pid = yield* Effect.mapError(decodePid(text), (cause) => Ffi.invalidError(called, cause));
                const running = yield* processes.watch(pid).pipe(
                    Stream.filter(({ executable }) => Option.exists(executable, (path) => path !== '/usr/libexec/xpcproxy')),
                    Stream.runHead,
                );
                return yield* Effect.fromOption(running, () => Ffi.notFoundError(called, `${label} ended before it ran its program`));
            }),
        };
    }),
}) {
    static readonly layerNoDeps = Layer.effect(this, this.make);
    static readonly layer = this.layerNoDeps.pipe(Layer.provide([CoreFoundation.layer, Processes.layer, Ffi.layer]));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInfoPlist = Schema.decodeUnknownEffect(InfoPlist);
const decodeLaunchdPlist = Schema.decodeUnknownEffect(LaunchdPlist);
const decodePid = Schema.decodeEffect(IntegerFromString);

const locate = (program: string) => (program.includes('/') ? [join('/', program)] : _PATH_STDPATH.split(':').map((folder) => join(folder, program)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Launchd };
