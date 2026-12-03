import type { dlopen, getInt32 } from 'node:ffi';
import { constants, cp } from 'node:fs/promises';
import { constants as system } from 'node:os';
import { basename, dirname, join } from 'node:path';
import { platform } from 'node:process';
import { getSystemErrorMessage } from 'node:util';
import { Worker } from 'node:worker_threads';
import { Array, Effect, FileSystem, PlatformError, Schema, Struct } from 'effect';
import { inside } from '#/files';
import { NxError, request } from '#/runtime';

// --- [CONSTANTS] -----------------------------------------------------------------------

const errnoTags = new Map<number, PlatformError.SystemErrorTag>([
    [system.errno.ENOENT, 'NotFound'],
    [system.errno.EACCES, 'PermissionDenied'],
    [system.errno.EPERM, 'PermissionDenied'],
    [system.errno.EEXIST, 'AlreadyExists'],
    [system.errno.EISDIR, 'BadResource'],
    [system.errno.ENOTDIR, 'BadResource'],
    [system.errno.ELOOP, 'BadResource'],
    [system.errno.EBUSY, 'Busy'],
]);

// --- [MODELS] --------------------------------------------------------------------------

const Exchanged = Schema.Struct({ images: Schema.Array(Schema.String), refused: Schema.NullOr(Schema.Struct({ index: Schema.Int, syscall: Schema.String, code: Schema.Int })) }).annotate({
    description:
        'What the swap worker answers: the path each running process launched its executable from, read through KERN_PROCARGS2 on darwin and listing none elsewhere, and the first staged pair whose rename the system refused with its errno, the pairs before it swapped, or null once every pair took its target path',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const swap = (ffi: { readonly dlopen: typeof dlopen; readonly getInt32: typeof getInt32 }, { system: host, pairs }: { readonly system: NodeJS.Platform; readonly pairs: readonly (readonly [from: string, to: string, held: boolean])[] }): typeof Exchanged.Encoded => {
    const hosts = {
        darwin: () => {
            const {
                renamex_np: rename,
                __error: errno,
                proc_listallpids: listed,
                sysctl,
                sysctlbyname,
            } = ffi.dlopen(null, {
                renamex_np: { arguments: ['string', 'string', 'u32'], return: 'i32' },
                __error: { return: 'pointer' },
                proc_listallpids: { arguments: ['buffer', 'i32'], return: 'i32' },
                sysctl: { arguments: ['buffer', 'u32', 'buffer', 'buffer', 'pointer', 'u64'], return: 'i32' },
                sysctlbyname: { arguments: ['string', 'buffer', 'buffer', 'pointer', 'u64'], return: 'i32' },
            }).functions;
            const [CTL_KERN, KERN_PROCARGS2, argmax, decoder] = [1, 49, new Int32Array(1), new TextDecoder()];
            return {
                syscall: 'renamex_np',
                exchange: (from: string, to: string, held: boolean) => rename(from, to, held ? 0x2 : 0),
                errno,
                images: () => {
                    const [pids, read] = [new Int32Array(listed(null, 0)), new BigUint64Array([BigInt(argmax.byteLength)])];
                    sysctlbyname('kern.argmax', argmax, read, null, 0n);
                    const args = new Uint8Array(argmax.at(0) ?? 0);
                    return globalThis.Array.from(pids.subarray(0, listed(pids, pids.byteLength)), (pid) => {
                        read[0] = BigInt(args.byteLength);
                        return sysctl(new Int32Array([CTL_KERN, KERN_PROCARGS2, pid]), 3, args, read, null, 0n) === 0 ? decoder.decode(args.subarray(Int32Array.BYTES_PER_ELEMENT, args.indexOf(0, Int32Array.BYTES_PER_ELEMENT))) : '';
                    }).filter((image) => image !== '');
                },
            };
        },
        linux: () => {
            const { renameat2: rename, __errno_location: errno } = ffi.dlopen(null, { renameat2: { arguments: ['i32', 'string', 'i32', 'string', 'u32'], return: 'i32' }, __errno_location: { return: 'pointer' } }).functions;
            const AT_FDCWD = -100;
            return { syscall: 'renameat2', exchange: (from: string, to: string, held: boolean) => rename(AT_FDCWD, from, AT_FDCWD, to, held ? 0x2 : 0), errno, images: (): readonly string[] => [] };
        },
    };
    const { syscall, exchange, errno, images } = hosts[host === 'darwin' ? 'darwin' : 'linux']();
    const refused = pairs.reduce<typeof Exchanged.Encoded.refused>((found, [from, to, held], index) => found ?? (exchange(from, to, held) === 0 ? null : { index, syscall, code: ffi.getInt32(errno()) }), null);
    return { images: images(), refused };
};

const installed = Effect.fnUntraced(function* <E = never, R = never>(pairs: readonly (readonly [from: string, to: string])[], prepared: (staged: string) => Effect.Effect<unknown, E, R> = () => Effect.void) {
    const fs = yield* FileSystem.FileSystem;
    const staged = yield* Effect.forEach(pairs, ([from, to]) =>
        Effect.gen(function* () {
            yield* fs.makeDirectory(dirname(to), { recursive: true });
            const at = join(yield* fs.makeTempDirectoryScoped({ directory: dirname(to), prefix: `.${basename(to)}-` }), basename(to));
            yield* Effect.tryPromise({ try: () => cp(from, at, { recursive: true, verbatimSymlinks: true, preserveTimestamps: true, mode: constants.COPYFILE_FICLONE }), catch: NxError.of({ _tag: 'Failed', step: 'copy' }, from) });
            yield* prepared(at);
            return { from: at, to, held: yield* fs.exists(to) };
        }),
    );
    const { images, rest } =
        platform === 'win32' || !Array.isReadonlyArrayNonEmpty(staged)
            ? { images: Array.empty<string>(), rest: staged }
            : yield* request(
                  Effect.sync(
                      () =>
                          new Worker(`import { dlopen, getInt32 } from 'node:ffi'; import { parentPort, workerData } from 'node:worker_threads'; parentPort.postMessage((${swap.toString()})({ dlopen, getInt32 }, workerData));`, {
                              eval: true,
                              execArgv: ['--disable-warning=ExperimentalWarning'],
                              workerData: { system: platform, pairs: staged.map(({ from, to, held }) => [from, to, held] as const) },
                          }),
                  ),
                  Exchanged,
                  NxError.of({ _tag: 'Failed', step: 'swap' }, staged.map(Struct.get('to')).join(' ')),
              ).pipe(
                  Effect.flatMap(({ images: running, refused }) =>
                      refused === null || [system.errno.ENOTSUP, system.errno.EINVAL, system.errno.EXDEV].includes(refused.code)
                          ? Effect.succeed({ images: running, rest: staged.slice(refused?.index ?? staged.length) })
                          : PlatformError.systemError({ _tag: errnoTags.get(refused.code) ?? 'Unknown', module: 'FileSystem', method: 'installed', syscall: refused.syscall, pathOrDescriptor: staged[refused.index]?.to, description: getSystemErrorMessage(-refused.code) }),
                  ),
              );
    yield* Effect.forEach(
        rest,
        ({ from, to, held }) =>
            held
                ? Effect.andThen(
                      Effect.flatMap(fs.makeTempDirectory({ directory: dirname(from) }), (aside) => fs.rename(to, join(aside, basename(to)))),
                      fs.rename(from, to),
                  )
                : fs.rename(from, to),
        { discard: true },
    );
    return images.filter((image) => staged.some(({ to }) => inside(to)(image)));
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installed };
