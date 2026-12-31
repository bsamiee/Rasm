import { createServer, type Server, type Socket } from 'node:net';
import { Readable } from 'node:stream';
import { SshReader, SshWriter } from '@peculiar/ssh';
import { Array, Cause, Effect, Function, Match, Option, Predicate, Record, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const MUX = { hello: 0x00_00_00_01, version: 4, check: 0x10_00_00_04, alive: 0x80_00_00_05, proxy: 0x10_00_00_0f, proxied: 0x80_00_00_0f, pid: 4242 } as const;
const CHANNEL = { open: 90, confirm: 91, windowAdjust: 93, data: 94, extendedData: 95, eof: 96, close: 97, request: 98, success: 99, failure: 100 } as const;
const SFTP = { init: 1, version: 2, open: 3, close: 4, read: 5, write: 6, fstat: 8, fsetstat: 10, opendir: 11, readdir: 12, realpath: 16, stat: 17, status: 101, handle: 102, data: 103, name: 104, attrs: 105, extended: 200, extendedReply: 201 } as const;
const PACKET = 32 * 1024;

const controls = new Map<number, (id: number) => Fields>([
    [MUX.hello, () => [MUX.hello, MUX.version]],
    [MUX.check, (id) => [MUX.alive, id, MUX.pid]],
    [MUX.proxy, (id) => [MUX.proxied, id]],
]);

// --- [TYPES] ---------------------------------------------------------------------------

type Fields = readonly (number | bigint | string | boolean | Uint8Array)[];
type Send<Kinds> = (kind: keyof Kinds, ...fields: Fields) => void;
type Handlers<Kinds> = Readonly<Partial<Record<keyof Kinds, (message: SshReader, send: Send<Kinds>) => void>>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const frame = (head: readonly number[], fields: Fields) => {
    const writer = new SshWriter();
    writer.writeUint32(0);
    head.forEach((byte) => writer.writeUint8(byte));
    fields.forEach(
        Match.type<Fields[number]>().pipe(
            Match.when(Predicate.isNumber, (value) => writer.writeUint32(value)),
            Match.when(Predicate.isBigInt, (value) => writer.writeUint64(value)),
            Match.when(Predicate.isBoolean, (value) => writer.writeUint8(value ? 1 : 0)),
            Match.when(Predicate.isString, (value) => writer.writeString(value)),
            Match.orElse((value) => writer.writeMpInt(value)),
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

const splitBytes = (bytes: Uint8Array, size: number) => Array.makeBy(Math.ceil(bytes.length / size), (index) => bytes.subarray(index * size, (index + 1) * size));

const byCode = <Kinds extends Readonly<Record<string, number>>>(kinds: Kinds, handlers: Handlers<Kinds>) => new Map<number | undefined, Handlers<Kinds>[keyof Kinds]>(Record.toEntries(kinds).map(([name, code]) => [code, handlers[name]] as const));

// --- [FIXTURES] ------------------------------------------------------------------------

const fakeControlMaster = Effect.fnUntraced(function* (control: string, { step = PACKET * PACKET, sftp, ...channel }: Handlers<typeof CHANNEL> & { readonly step?: number; readonly sftp?: Handlers<typeof SFTP> } = {}) {
    const sockets = new Set<Socket>();
    return yield* Effect.acquireRelease(
        Effect.callback<Server, Cause.UnknownError>((resume) => {
            const server = createServer((socket) => {
                sockets.add(socket);
                socket.once('close', () => {
                    sockets.delete(socket);
                });
                const requests = new Readable({ read: Function.constVoid });
                const send: Send<typeof CHANNEL> = (kind, ...fields) => {
                    splitBytes(frame([0, CHANNEL[kind]], [0, ...fields]), step).forEach((part) => {
                        socket.write(part);
                    });
                };
                const sendSftp: Send<typeof SFTP> = (kind, ...fields) => {
                    splitBytes(frame([SFTP[kind]], fields), PACKET).forEach((part) => send('data', part));
                };
                const channels = byCode(CHANNEL, {
                    open: () => send('confirm', 7, 64 * PACKET, PACKET),
                    request: () => send('success'),
                    ...(sftp !== undefined && {
                        data: (message: SshReader) => {
                            const chunk = message.readMpInt();
                            send('windowAdjust', chunk.length);
                            requests.push(chunk);
                        },
                    }),
                    ...channel,
                });
                const files = byCode(SFTP, {
                    init: (_, sendReply) => sendReply('version', 3),
                    open: (request, sendReply) => sendReply('handle', request.readUint32(), request.readString()),
                    close: (request, sendReply) => sendReply('status', request.readUint32(), 0),
                    realpath: (request, sendReply) => sendReply('name', request.readUint32(), 1, request.readString(), '', 0),
                    ...sftp,
                });
                socket.on('error', Function.constVoid);
                onFrame(requests, (body) => {
                    const request = new SshReader(body);
                    files.get(request.readUint8())?.(request, sendSftp);
                });
                onFrame(socket, (body) => {
                    const message = new SshReader(body);
                    const [, type = 0] = body;
                    UndefinedOr.match(controls.get(message.readUint32()), {
                        onDefined: (answered) => {
                            socket.write(frame([], answered(message.readUint32())));
                        },
                        onUndefined: () => {
                            message.seek(type === CHANNEL.open ? 2 : 6);
                            channels.get(type)?.(message, send);
                        },
                    });
                });
            });
            server.once('error', (cause) => resume(new Cause.UnknownError(cause)));
            server.listen(control, () => resume(Effect.succeed(server)));
        }),
        (server) =>
            Effect.sync(() => {
                server.close();
                sockets.forEach((socket) => {
                    socket.destroy();
                });
            }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { fakeControlMaster };
