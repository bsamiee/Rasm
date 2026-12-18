import { createServer } from 'node:net';
import { pid } from 'node:process';
import { Readable } from 'node:stream';
import { SshReader, SshWriter } from '@peculiar/ssh';
import { Array, Bytes, Effect, Function, Match, Option, Order, Predicate, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MUX = { hello: 0x00_00_00_01, version: 4, aliveCheck: 0x10_00_00_04, alive: 0x80_00_00_05, proxy: 0x10_00_00_0f, proxied: 0x80_00_00_0f } as const;
const CHANNEL = { open: 90, confirm: 91, windowAdjust: 93, data: 94, request: 98, success: 99, window: 2 * 1024 * 1024, packet: 32 * 1024 } as const;
const SFTP = { init: 1, version: 2, open: 3, close: 4, read: 5, write: 6, fstat: 8, status: 101, handle: 102, data: 103, attrs: 105, extended: 200, extendedReply: 201 } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const frame = (prefix: readonly number[], ...fields: readonly (number | bigint | string | Uint8Array)[]) => {
    const writer = new SshWriter();
    writer.writeUint32(0);
    prefix.forEach((byte) => writer.writeUint8(byte));
    fields.forEach(
        Match.type<(typeof fields)[number]>().pipe(
            Match.when(Predicate.isNumber, (value) => writer.writeUint32(value)),
            Match.when(Predicate.isBigInt, (value) => writer.writeUint64(value)),
            Match.when(Predicate.isString, (value) => writer.writeString(value)),
            Match.when(Predicate.isUint8Array, (value) => writer.writeMpInt(value)),
            Match.exhaustive,
        ),
    );
    const end = writer.getOffset();
    writer.seek(0);
    writer.writeUint32(end - 4);
    writer.seek(end);
    return writer.toUint8Array();
};

const onFrame = (source: Readable, handle: (body: Uint8Array) => void) => {
    const take = (size: number, next: (bytes: Uint8Array) => void): void =>
        Option.match(Option.liftPredicate(Predicate.isUint8Array)(source.read(size)), {
            onNone: () => {
                source.once('readable', () => take(size, next));
            },
            onSome: next,
        });
    const advance = (): void =>
        take(4, (length) =>
            take(new SshReader(length).readUint32(), (body) => {
                handle(body);
                advance();
            }),
        );
    advance();
};

const controlMaster = (control: string, files: ReadonlyMap<string, Uint8Array>) => {
    const uploads = new Map<string, Map<bigint, Uint8Array>>();
    const status = (id: number, code: number) => frame([SFTP.status], id, code, '', '');
    const answers = new Map<number, (request: SshReader) => Uint8Array>([
        [SFTP.init, () => frame([SFTP.version], 3, 'limits@openssh.com', '1')],
        [SFTP.extended, (request) => frame([SFTP.extendedReply], request.readUint32(), 262_144n, 261_120n, 261_120n, 64n)],
        [
            SFTP.open,
            (request) => {
                const id = request.readUint32();
                const path = request.readString();
                uploads.set(path, new Map());
                return frame([SFTP.handle], id, path);
            },
        ],
        [SFTP.fstat, (request) => frame([SFTP.attrs], request.readUint32(), 1, BigInt(files.get(request.readString())?.length ?? 0))],
        [
            SFTP.read,
            (request) => {
                const id = request.readUint32();
                const file = files.get(request.readString());
                const offset = Number(request.readUint64());
                const part = file?.subarray(offset, offset + request.readUint32());
                return part === undefined || part.length === 0 ? status(id, 1) : frame([SFTP.data], id, part);
            },
        ],
        [
            SFTP.write,
            (request) => {
                const id = request.readUint32();
                uploads.get(request.readString())?.set(request.readUint64(), request.readMpInt());
                return status(id, 0);
            },
        ],
        [SFTP.close, (request) => status(request.readUint32(), 0)],
    ]);
    return Effect.acquireRelease(
        Effect.callback<ReturnType<typeof createServer>>((resume) => {
            const server = createServer((socket) => {
                const sftp = new Readable({ read: Function.constVoid });
                const send = (type: number, ...fields: readonly (number | Uint8Array)[]) => {
                    socket.write(frame([0, type], 0, ...fields));
                };
                const controls = new Map<number, (id: number) => Uint8Array>([
                    [MUX.hello, () => frame([], MUX.hello, MUX.version)],
                    [MUX.aliveCheck, (id) => frame([], MUX.alive, id, pid)],
                    [MUX.proxy, (id) => frame([], MUX.proxied, id)],
                ]);
                const channels = new Map<number, (message: SshReader) => void>([
                    [CHANNEL.open, () => send(CHANNEL.confirm, 0, CHANNEL.window, CHANNEL.packet)],
                    [CHANNEL.request, () => send(CHANNEL.success)],
                    [
                        CHANNEL.data,
                        (message) => {
                            const chunk = message.readMpInt();
                            send(CHANNEL.windowAdjust, chunk.length);
                            sftp.push(chunk);
                        },
                    ],
                ]);
                socket.on('error', Function.constVoid);
                onFrame(sftp, (body) => {
                    const request = new SshReader(body);
                    const reply = Option.getOrThrow(Option.fromUndefinedOr(answers.get(request.readUint8())))(request);
                    Array.makeBy(Math.ceil(reply.length / CHANNEL.packet), (index) => reply.subarray(index * CHANNEL.packet, (index + 1) * CHANNEL.packet)).forEach((part) => send(CHANNEL.data, part));
                });
                onFrame(socket, (body) => {
                    const [, type = 0] = body;
                    const message = new SshReader(body);
                    const answer = controls.get(message.readUint32());
                    message.seek(type === 0 ? 4 : 6);
                    UndefinedOr.match(answer, {
                        onUndefined: () => channels.get(type)?.(message),
                        onDefined: (encode) => {
                            socket.write(encode(message.readUint32()));
                        },
                    });
                });
            });
            server.listen(control, () => resume(Effect.succeed(server)));
        }),
        (server) => Effect.sync(() => server.close()),
    ).pipe(Effect.as((path: string) => Bytes.concat(Array.sortWith(uploads.get(path) ?? [], ([offset]) => offset, Order.BigInt).map(([, bytes]) => bytes))));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { controlMaster };
