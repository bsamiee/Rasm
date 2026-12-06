import { createReadStream } from 'node:fs';
import { realpath, stat } from 'node:fs/promises';
import { createServer, type IncomingMessage, type Server, type ServerResponse } from 'node:http';
import { extname, join, relative, resolve } from 'node:path';
import process from 'node:process';
import { emitReadySignal, type ExecutorContext, logger } from '@nx/devkit';
import { getListeningUrl } from '@nx/devkit/internal';
import { evaluate } from '@rasm/nx/worker';
import { Cause, Effect, Option, Record, Result, Schema, Stream, String } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MIME_TYPES: Readonly<Record<string, string>> = {
    '.avif': 'image/avif',
    '.cjs': 'text/javascript; charset=utf-8',
    '.css': 'text/css; charset=utf-8',
    '.gif': 'image/gif',
    '.html': 'text/html; charset=utf-8',
    '.ico': 'image/x-icon',
    '.jpeg': 'image/jpeg',
    '.jpg': 'image/jpeg',
    '.js': 'text/javascript; charset=utf-8',
    '.json': 'application/json; charset=utf-8',
    '.map': 'application/json; charset=utf-8',
    '.mjs': 'text/javascript; charset=utf-8',
    '.mp4': 'video/mp4',
    '.otf': 'font/otf',
    '.png': 'image/png',
    '.svg': 'image/svg+xml',
    '.ttf': 'font/ttf',
    '.txt': 'text/plain; charset=utf-8',
    '.wasm': 'application/wasm',
    '.webm': 'video/webm',
    '.webmanifest': 'application/manifest+json; charset=utf-8',
    '.webp': 'image/webp',
    '.woff': 'font/woff',
    '.woff2': 'font/woff2',
    '.xml': 'application/xml; charset=utf-8',
};

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    staticFilePath: Schema.NonEmptyString.annotate({ description: 'Directory of built Storybook static assets, relative to the workspace root' }),
    host: Schema.NonEmptyString.annotate({ description: 'Hostname or IP address to bind the static preview server to', default: '127.0.0.1' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('127.0.0.1'))),
    port: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0), Schema.isLessThanOrEqualTo(65_535))
        .annotate({ description: 'Port to bind the static preview server to (0 picks an ephemeral port)', default: 4400 })
        .pipe(Schema.withDecodingDefaultKey(Effect.succeed(4400))),
}).annotate({
    description: 'Serves a built Storybook static output directory over HTTP and emits an Nx ready signal once listening',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const readStat = (at: string) => Effect.tryPromise({ try: () => stat(at), catch: (cause) => new Cause.UnknownError(cause, `failed to stat ${at}`) }).pipe(Effect.option);

const readRealpath = (at: string) => Effect.tryPromise({ try: () => realpath(at), catch: (cause) => new Cause.UnknownError(cause, `failed to resolve ${at}`) }).pipe(Effect.option);

const extractPathname = (rawUrl: string): Result.Result<string, null> => {
    const trimmed = rawUrl.startsWith('http://') || rawUrl.startsWith('https://') ? Result.try({ try: () => new URL(rawUrl).pathname, catch: () => null }) : Result.succeed(rawUrl.split(/[?#]/u, 1)[0] ?? '/');
    return Result.flatMap(trimmed, (pathname) => Result.try({ try: () => decodeURIComponent(pathname), catch: () => null }));
};

const resolveAsset = Effect.fnUntraced(function* (realRootDir: string, candidate: string) {
    const info = yield* readStat(candidate);
    if (Option.isNone(info)) {
        return { kind: 'missing' as const };
    }
    const isDirectory = info.value.isDirectory();
    if (!isDirectory && !info.value.isFile()) {
        return { kind: 'missing' as const };
    }
    const target = isDirectory ? join(candidate, 'index.html') : candidate;
    const targetInfo = isDirectory ? yield* readStat(target) : info;
    if (Option.isNone(targetInfo) || !targetInfo.value.isFile()) {
        return { kind: 'missing' as const };
    }
    const resolved = yield* readRealpath(target);
    if (Option.isNone(resolved)) {
        return { kind: 'missing' as const };
    }
    if (!evaluate.isContained(relative(realRootDir, resolved.value))) {
        return { kind: 'forbidden' as const };
    }
    return { kind: 'found' as const, filePath: resolved.value, size: targetInfo.value.size };
});

const streamFile = (filePath: string, res: ServerResponse) =>
    Effect.callback<void>((resume) => {
        const stream = createReadStream(filePath);
        const finish = () => {
            resume(Effect.void);
        };
        stream.once('error', () => {
            res.destroy();
            resume(Effect.void);
        });
        res.once('finish', finish);
        res.once('error', finish);
        stream.pipe(res);
        return Effect.sync(() => {
            res.off('finish', finish);
            res.off('error', finish);
            stream.destroy();
        });
    });

const handleRequest = Effect.fnUntraced(function* (rootDir: string, realRootDir: string, req: IncomingMessage, res: ServerResponse) {
    if (req.method !== 'GET' && req.method !== 'HEAD') {
        res.writeHead(405, { Allow: 'GET, HEAD' }).end();
        return;
    }
    const decoded = extractPathname(req.url ?? '/');
    if (Result.isFailure(decoded) || decoded.success.includes('\0')) {
        res.writeHead(400).end();
        return;
    }
    const candidate = resolve(rootDir, decoded.success.replace(/^\/+/u, ''));
    if (!evaluate.isContained(relative(rootDir, candidate))) {
        res.writeHead(403).end();
        return;
    }
    const asset = yield* resolveAsset(realRootDir, candidate);
    if (res.writableEnded || res.destroyed) {
        return;
    }
    if (asset.kind === 'forbidden') {
        res.writeHead(403).end();
        return;
    }
    if (asset.kind === 'missing') {
        res.writeHead(404).end();
        return;
    }
    res.writeHead(200, {
        'Content-Type': Option.getOrElse(Record.get(MIME_TYPES, String.toLowerCase(extname(asset.filePath))), () => 'application/octet-stream'),
        'Content-Length': asset.size,
        'Cache-Control': 'no-cache',
    });
    if (req.method === 'HEAD') {
        res.end();
        return;
    }
    yield* streamFile(asset.filePath, res);
});

const respondServerError = (res: ServerResponse) =>
    Effect.sync(() => {
        if (res.writableEnded || res.destroyed) {
            return;
        }
        if (!res.headersSent) {
            res.writeHead(500);
        }
        res.end();
    });

const closeServer = (server: Server) => {
    if (server.listening) {
        server.closeAllConnections();
        server.close();
    }
};

const startServer = (rootDir: string, realRootDir: string, port: number, host: string) =>
    Effect.callback<Server, Cause.UnknownError>((resume) => {
        const server = createServer((req, res) => {
            const fiber = Effect.runFork(handleRequest(rootDir, realRootDir, req, res).pipe(Effect.catchCause(() => respondServerError(res))));
            res.once('close', () => {
                if (!res.writableEnded) {
                    fiber.interruptUnsafe();
                }
            });
        });
        const onError = (cause: Error) => {
            resume(Effect.fail(new Cause.UnknownError(cause, `Storybook preview server failed to listen on ${host}:${port}`)));
        };
        server.once('error', onError);
        server.listen(port, host, () => {
            server.off('error', onError);
            resume(Effect.succeed(server));
        });
        return Effect.sync(() => {
            server.off('error', onError);
            closeServer(server);
        });
    });

const awaitClose = (server: Server) =>
    server.listening
        ? Effect.callback<void>((resume) => {
              const stop = () => {
                  closeServer(server);
              };
              const onClose = () => {
                  resume(Effect.void);
              };
              server.once('close', onClose);
              process.once('SIGINT', stop);
              process.once('SIGTERM', stop);
              return Effect.sync(() => {
                  server.off('close', onClose);
                  process.off('SIGINT', stop);
                  process.off('SIGTERM', stop);
              });
          })
        : Effect.void;

// --- [COMPOSITION] ---------------------------------------------------------------------

const serve = (raw: unknown, context: ExecutorContext): AsyncIterableIterator<{ readonly success: boolean; readonly baseUrl?: string }> =>
    Stream.unwrap(
        Effect.gen(function* () {
            const { staticFilePath, host, port } = yield* Schema.decodeUnknownEffect(Options)(raw);
            const rootDir = resolve(context.root, staticFilePath);
            const rootInfo = yield* readStat(rootDir);
            if (Option.isNone(rootInfo) || !rootInfo.value.isDirectory()) {
                return yield* new Cause.IllegalArgumentError(`${staticFilePath} is not a directory`);
            }
            const realRootDir = Option.getOrElse(yield* readRealpath(rootDir), () => rootDir);
            const server = yield* Effect.acquireRelease(startServer(rootDir, realRootDir, port, host), (listening) =>
                Effect.sync(() => {
                    closeServer(listening);
                }),
            );
            const listeningUrl = getListeningUrl(server.address(), false);
            if (listeningUrl === undefined) {
                return yield* new Cause.NoSuchElementError('Storybook preview server bound no TCP address');
            }
            emitReadySignal(server);
            const baseUrl = listeningUrl.replace(/\/$/u, '');
            logger.info(`Storybook preview listening at ${baseUrl}`);
            return Stream.make({ success: true, baseUrl }).pipe(Stream.concat(Stream.fromEffect(awaitClose(server)).pipe(Stream.drain)));
        }),
    )
        .pipe(Stream.toReadableStream())
        .values();

const execute = Object.assign(serve, { options: Options });

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
