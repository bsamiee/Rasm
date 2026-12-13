import { execFile } from 'node:child_process';
import { constants, watch } from 'node:fs';
import { glob, open, readFile, stat } from 'node:fs/promises';
import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, resolve } from 'node:path';
import process, { env } from 'node:process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const validDir = (raw) => (typeof raw === 'string' && raw.length > 0 && raw.trim() === raw && !raw.includes('\u0000') && !/[,;]/u.test(raw) && isAbsolute(raw) ? resolve(raw) : null);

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

const existingAncestor = async (dir) => {
    const info = await stat(dir).catch(() => null);
    if (info?.isDirectory()) {
        return dir;
    }
    const parent = dirname(dir);
    return parent === dir ? null : existingAncestor(parent);
};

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
    const offsets = new Map();
    const cooldowns = new Map();
    const pending = new Map();
    const watched = new Set();
    const parentWatchers = new Map();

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
            const start = initial ? size : prior?.dev === dev && prior.ino === ino && prior.offset <= size ? prior.offset : 0;
            if (size === start) {
                offsets.set(boardPath, { dev, ino, offset: start });
                return '';
            }
            const { buffer, bytesRead } = await handle.read({ buffer: new Uint8Array(size - start), position: start });
            const complete = buffer.subarray(0, bytesRead).lastIndexOf(0x0a) + 1;
            offsets.set(boardPath, { dev, ino, offset: start + complete });
            return decoder.decode(buffer.subarray(0, complete));
        } catch (error) {
            if (error?.code !== 'ENOENT') {
                throw error;
            }
            offsets.delete(boardPath);
            return '';
        }
    };

    const inspectBoard = (boardPath, initial = false) => {
        const inspect = async () => {
            if (controller.signal.aborted) {
                return;
            }
            const candidates = (await readBoard(boardPath, initial))
                .split('\n')
                .values()
                .map((line) => line.trim())
                .filter(Boolean)
                .map(parseJson)
                .filter((msg) => typeof msg?.text === 'string')
                .map(({ agent, text: raw }) => {
                    const text = raw.trim();
                    const done = agent === 'coordinator' && /^\[done\](?=$|\s|[:\-—])/iu.test(text) && !/(?:^|[\s([])(?:@[a-z0-9][a-z0-9_-]*|@#[a-z][a-z0-9-]*)(?=$|[\s.,:;!?)\]])/iu.test(text);
                    return { agent: typeof agent === 'string' ? agent : '', text, stall: /\[stall\]/iu.test(text), done };
                })
                .filter(({ stall, done }) => stall || done)
                .toArray();
            if (candidates.length === 0 || controller.signal.aborted) {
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
            cooldowns.entries().filter(([, at]) => now - at >= cooldown).forEach(([expired]) => cooldowns.delete(expired));
            candidates
                .forEach(({ agent, text, stall, done }) => {
                    const role = members?.[agent]?.role;
                    const canInferMonitor = typeof role !== 'string' || role === '' || role === 'worker';
                    const monitor = role === 'monitor' || (canInferMonitor && /^monitor(?:-\d+)?$/u.test(agent));
                    const heading = stall && monitor ? 'Antigravity Swarm Stall' : done ? 'Antigravity Swarm Done' : null;
                    const key = JSON.stringify([swarmId, heading]);
                    if (heading === null || controller.signal.aborted || cooldowns.has(key)) {
                        return;
                    }
                    cooldowns.set(key, now);
                    const clean = text.replaceAll(/\s+/gu, ' ').trim();
                    const message = clean.length > 140 ? `${clean.slice(0, 139).replace(/[\ud800-\udbff]$/u, '')}…` : clean;
                    execFile('osascript', ['-e', 'on run argv\n  display notification (item 3 of argv) with title (item 1 of argv) subtitle (item 2 of argv)\nend run', heading, subtitle, message], { signal: controller.signal }, (error, _stdout, stderr) => {
                        if (error && error.name !== 'AbortError' && error.code !== 'ABORT_ERR') {
                            const detail = typeof stderr === 'string' && stderr.trim().length > 0 ? ` (${stderr.trim()})` : '';
                            report(`osascript failed${detail}`)(error);
                        }
                    });
                });
        };
        const next = Promise.resolve(pending.get(boardPath)).then(inspect).catch(report(`failed inspecting ${boardPath}`)).finally(() => {
            if (pending.get(boardPath) === next) {
                pending.delete(boardPath);
            }
        });
        pending.set(boardPath, next);
        return next;
    };

    const scanRoot = async (root, initial, patterns = ['*/.system_generated/swarm/board.jsonl', 'v1/*/*/*/.system_generated/swarm/board.jsonl']) => {
        const files = await Array.fromAsync(glob(patterns, { cwd: root })).catch(() => []);
        await Promise.all(files.map((rel) => inspectBoard(join(root, rel), initial)));
    };

    const attachRoot = async (root, initial) => {
        const info = await stat(root).catch(() => null);
        if (watched.has(root) || controller.signal.aborted) {
            return;
        }
        if (!info?.isDirectory()) {
            const ancestor = await existingAncestor(dirname(root));
            if (ancestor === null || parentWatchers.has(ancestor) || watched.has(root) || controller.signal.aborted) {
                return;
            }
            const watcher = watch(ancestor, { signal: controller.signal }, () => {
                Promise.all(roots.filter((candidate) => !watched.has(candidate)).map((candidate) => attachRoot(candidate, false))).catch(report(`failed attaching root under ${ancestor}`));
            });
            watcher.on('error', (error) => {
                parentWatchers.delete(ancestor);
                report(`failed watching ${ancestor}`)(error);
            });
            parentWatchers.set(ancestor, watcher);
            return attachRoot(root, false);
        }
        const watcher = watch(root, { recursive: true, signal: controller.signal }, (_event, filename) => {
            scanned.then(() => {
                if (typeof filename !== 'string') {
                    return scanRoot(root, false);
                }
                const id = /^(?<id>v1\/[^/]+\/[^/]+\/[^/]+|[^./][^/]*)\/\.system_generated\/swarm(?:\/board\.jsonl)?$/u.exec(filename)?.groups?.id ?? /^(?<id>(?!v1(?:\/|$))[^./][^/]*)(?:\/\.system_generated)?$/u.exec(filename)?.groups?.id;
                return id !== undefined
                    ? inspectBoard(join(root, id, '.system_generated', 'swarm', 'board.jsonl'))
                    : filename === 'v1' || filename.startsWith('v1/')
                        ? scanRoot(root, false, ['v1/*/*/*/.system_generated/swarm/board.jsonl'])
                        : undefined;
            }).catch(report(`failed scanning ${root}`));
        });
        watcher.on('error', (error) => {
            watched.delete(root);
            report(`failed watching ${root}`)(error);
        });
        watched.add(root);
        const scanned = scanRoot(root, initial);
        if (roots.every((candidate) => watched.has(candidate))) {
            parentWatchers.forEach((held) => {
                held.close();
            });
            parentWatchers.clear();
        }
        await scanned;
    };

    process.once('SIGTERM', () => controller.abort());
    process.once('SIGINT', () => controller.abort());

    await Promise.all(roots.map((root) => attachRoot(root, true)));
    if (!controller.signal.aborted) {
        process.stdout.write(`[swarm_notifier] watching ${roots.join(', ')}\n`);
    }
}
