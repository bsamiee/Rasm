import { execFile } from 'node:child_process';
import { constants, watch } from 'node:fs';
import { glob, open, readFile, stat } from 'node:fs/promises';
import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, matchesGlob, resolve, sep } from 'node:path';
import process, { env } from 'node:process';
import { setInterval } from 'node:timers/promises';

// --- [CONSTANTS] -----------------------------------------------------------------------

const boardTail = ['.system_generated', 'swarm', 'board.jsonl'];
const boardLayouts = [
    ['*', ...boardTail],
    ['v1', ...Array.from({ length: 3 }, () => '{*,.*}'), ...boardTail],
];
const boardPatterns = boardLayouts.map((layout) => join(...layout));

// --- [OPERATIONS] ----------------------------------------------------------------------

const validDir = (raw) => (typeof raw === 'string' && raw.trim() === raw && !raw.includes('\u0000') && !/[,;]/u.test(raw) && isAbsolute(raw) ? resolve(raw) : null);

const parseJson = (raw) => {
    try {
        return JSON.parse(raw);
    } catch {
        return null;
    }
};

const report = (context) => (error) => {
    process.stderr.write(`[swarm_notifier] ${context}: ${Error.isError(error) ? error.message : JSON.stringify(error)}\n`);
};

const missingPath = (error) => error?.code === 'ENOENT' || error?.code === 'ENOTDIR';

// --- [COMPOSITION] ---------------------------------------------------------------------

if (process.platform === 'darwin') {
    const rawCooldown = Number(env.SWARM_NOTIFIER_COOLDOWN_MS);
    const cooldown = Number.isFinite(rawCooldown) && rawCooldown > 0 ? Math.round(rawCooldown) : 30_000;
    const execDir = validDir(env.ANTIGRAVITY_EXECUTABLE_DATA_DIR);
    const execParent = execDir === null ? undefined : /^(?<parent>.*)\/sidecar_data(?:\/|$)/u.exec(execDir)?.groups?.parent;
    const roots = [
        ...new Set(
            [validDir(env.ANTIGRAVITY_SIDECAR_APP_DATA_DIR), execParent === '' ? '/' : execParent]
                .filter(Boolean)
                .map((dir) => join(dir, 'brain'))
                .concat(['antigravity', 'antigravity-cli', 'antigravity-ide'].map((name) => join(homedir(), '.gemini', name, 'brain'))),
        ),
    ];

    const decoder = new TextDecoder();
    const controller = new AbortController();
    const { signal } = controller;
    const offsets = new Map();
    const cooldowns = new Map();
    const pending = new Map();
    const rootWatchers = new Map();

    const serialize = (path, operation) => {
        const next = Promise.resolve(pending.get(path))
            .catch(() => undefined)
            .then(operation)
            .finally(() => {
                if (pending.get(path) === next) {
                    pending.delete(path);
                }
            });
        pending.set(path, next);
        return next;
    };

    const readBoard = async (boardPath, initial) => {
        try {
            await using handle = initial ? null : await open(boardPath, constants.O_RDONLY | constants.O_NONBLOCK);
            const info = await (handle?.stat() ?? stat(boardPath));
            if (!info.isFile()) {
                offsets.delete(boardPath);
                return '';
            }
            const { size, dev, ino } = info;
            const prior = offsets.get(boardPath);
            const priorOffset = prior?.dev === dev && prior.ino === ino && prior.offset <= size ? prior.offset : 0;
            const start = initial ? size : priorOffset;
            if (size === start) {
                offsets.set(boardPath, { dev, ino, offset: start });
                return '';
            }
            const { buffer, bytesRead } = await handle.read({ buffer: new Uint8Array(size - start), position: start });
            const complete = buffer.subarray(0, bytesRead).lastIndexOf(0x0a) + 1;
            offsets.set(boardPath, { dev, ino, offset: start + complete });
            return decoder.decode(buffer.subarray(0, complete));
        } catch (error) {
            if (!missingPath(error)) {
                throw error;
            }
            offsets.delete(boardPath);
            return '';
        }
    };

    const inspectBoard = (boardPath, initial = false) =>
        serialize(boardPath, async () => {
            const updates = signal.aborted ? '' : await readBoard(boardPath, initial);
            const candidates = updates
                .split('\n')
                .values()
                .map((line) => line.trim())
                .filter(Boolean)
                .map(parseJson)
                .filter((msg) => typeof msg?.text === 'string')
                .flatMap(({ agent, text: raw }) => {
                    const text = raw.trim();
                    const stall = /\[stall\]/iu.test(text);
                    const done = agent === 'coordinator' && /^\[done\](?=$|\s|[:\-—])/iu.test(text) && !/(?:^|[\s([])(?:@[a-z0-9][a-z0-9_-]*|@#[a-z][a-z0-9-]*)(?=$|[\s.,:;!?)\]])/iu.test(text);
                    return stall || done ? [{ agent: typeof agent === 'string' ? agent : '', text, stall, done }] : [];
                })
                .toArray();
            if (candidates.length === 0 || signal.aborted) {
                return;
            }
            const swarmDir = dirname(boardPath);
            const { title, members } = parseJson(await readFile(join(swarmDir, 'members.json'), 'utf-8').catch(() => '')) ?? {};
            const subtitle = (typeof title === 'string' && title.trim()) || 'Swarm';
            const swarmId = basename(dirname(dirname(swarmDir)));
            const coordinatorId = members?.coordinator?.conversation_id;
            if (typeof coordinatorId === 'string' && coordinatorId !== '' && coordinatorId !== swarmId) {
                return;
            }
            const now = performance.now();
            cooldowns
                .entries()
                .filter(([, at]) => now - at >= cooldown)
                .forEach(([expired]) => cooldowns.delete(expired));
            candidates.forEach(({ agent, text, stall, done }) => {
                const role = members?.[agent]?.role;
                const canInferMonitor = typeof role !== 'string' || role === '' || role === 'worker';
                const monitor = role === 'monitor' || (canInferMonitor && /^monitor(?:-\d+)?$/u.test(agent));
                const monitorStall = stall && monitor;
                if ((!monitorStall && !done) || signal.aborted) {
                    return;
                }
                const heading = monitorStall ? 'Antigravity Swarm Stall' : 'Antigravity Swarm Done';
                const key = JSON.stringify([swarmId, heading]);
                if (cooldowns.has(key)) {
                    return;
                }
                cooldowns.set(key, now);
                const clean = text.replaceAll(/\s+/gu, ' ').trim();
                const message = clean.length > 140 ? `${clean.slice(0, 139).replace(/[\uD800-\uDBFF]$/u, '')}…` : clean;
                execFile('osascript', ['-e', 'on run argv\n  display notification (item 3 of argv) with title (item 1 of argv) subtitle (item 2 of argv)\nend run', heading, subtitle, message], { signal }, (error, _stdout, stderr) => {
                    if (error && error.name !== 'AbortError' && error.code !== 'ABORT_ERR') {
                        const detail = typeof stderr === 'string' && stderr.trim().length > 0 ? ` (${stderr.trim()})` : '';
                        report(`osascript failed${detail}`)(error);
                    }
                });
            });
        }).catch(report(`failed inspecting ${boardPath}`));

    const scanRoot = async (root, initial, patterns = boardPatterns) => {
        const files = await Array.fromAsync(glob(patterns, { cwd: root }));
        await Promise.all(files.map((rel) => inspectBoard(join(root, rel), initial)));
    };

    const scanEvent = (root, filename) => {
        if (!filename) {
            return scanRoot(root, false);
        }
        const depth = filename.split(sep).length;
        const path = join(root, filename);
        return Promise.all(
            boardLayouts
                .values()
                .filter((layout) => depth <= layout.length && matchesGlob(filename, join(...layout.slice(0, depth))))
                .map((layout) => {
                    const remaining = layout.slice(depth);
                    return remaining.length > boardTail.length ? scanRoot(path, false, join(...remaining)) : inspectBoard(join(path, ...remaining));
                }),
        );
    };

    const refreshRoot = async (root, initial) => {
        try {
            const info = await stat(root, { bigint: true }).catch((error) => {
                if (!missingPath(error)) {
                    throw error;
                }
                return null;
            });
            const current = rootWatchers.get(root);
            if (signal.aborted || (info?.isDirectory() && current?.dev === info.dev && current.ino === info.ino)) {
                return;
            }
            current?.watcher.close();
            rootWatchers.delete(root);
            if (!info?.isDirectory()) {
                return;
            }
            const watcher = watch(root, { recursive: true, signal }, (_event, filename) => {
                scanned.then(() => (rootWatchers.get(root)?.watcher === watcher ? scanEvent(root, filename) : undefined)).catch(report(`failed scanning ${root}`));
            });
            watcher.on('error', (error) => {
                if (rootWatchers.get(root)?.watcher === watcher) {
                    rootWatchers.delete(root);
                    watcher.close();
                    report(`failed watching ${root}`)(error);
                }
            });
            rootWatchers.set(root, { watcher, dev: info.dev, ino: info.ino });
            const scanned = scanRoot(root, initial);
            await scanned;
        } catch (error) {
            if (!signal.aborted && !missingPath(error)) {
                report(`failed watching ${root}`)(error);
            }
        }
    };

    process.once('SIGTERM', () => controller.abort());
    process.once('SIGINT', () => controller.abort());

    await Promise.all(roots.map((root) => refreshRoot(root, true)));
    if (!signal.aborted) {
        process.stdout.write(`[swarm_notifier] watching ${roots.join(', ')}\n`);
    }
    try {
        for await (const _ of setInterval(1000, undefined, { signal })) {
            await Promise.all(roots.map((root) => refreshRoot(root, false)));
        }
    } catch (error) {
        if (error.cause !== signal.reason || !signal.aborted) {
            throw error;
        }
    }
}
