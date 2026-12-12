import { execFile } from 'node:child_process';
import { watch } from 'node:fs';
import { glob, open, readFile, stat } from 'node:fs/promises';
import { homedir } from 'node:os';
import { dirname, isAbsolute, join, relative, resolve } from 'node:path';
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
    const cooldownNs = BigInt(Math.round(Number.isFinite(rawCooldown) && rawCooldown > 0 ? rawCooldown : 30_000)) * 1_000_000n;
    const execDir = validDir(env.ANTIGRAVITY_EXECUTABLE_DATA_DIR);
    const execParent = execDir === null ? undefined : /^(?<parent>\/.*)\/sidecar_data(?:\/|$)/u.exec(execDir)?.groups?.parent;
    const roots = [
        ...new Set(
            [validDir(env.ANTIGRAVITY_SIDECAR_APP_DATA_DIR), execParent === '' ? '/' : (execParent ?? null)]
                .filter(Boolean)
                .map((dir) => join(dir, 'brain'))
                .concat(['antigravity', 'antigravity-cli', 'antigravity-ide'].map((name) => join(homedir(), '.gemini', name, 'brain')))
                .map((dir) => resolve(dir)),
        ),
    ];

    const decoder = new TextDecoder();
    const controller = new AbortController();
    const offsets = new Map();
    const cooldowns = new Map();
    const pending = new Map();
    const watched = new Set();
    const parentWatchers = new Map();

    const inspectBoard = (root, boardPath, initial) => {
        const prior = pending.get(boardPath);
        const read = async () => {
            await prior?.catch(() => undefined);
            const info = await stat(boardPath).catch(() => null);
            if (!info?.isFile()) {
                offsets.delete(boardPath);
                return;
            }
            if (initial) {
                offsets.set(boardPath, info.size);
                return;
            }
            const prev = offsets.get(boardPath);
            const startOffset = prev === undefined || info.size < prev ? 0 : prev;
            const length = info.size - startOffset;
            if (length <= 0) {
                offsets.set(boardPath, startOffset);
                return;
            }
            const readChunk = async () => {
                try {
                    const handle = await open(boardPath, 'r');
                    try {
                        const bytes = new Uint8Array(length);
                        const { bytesRead } = await handle.read(bytes, 0, length, startOffset);
                        return bytes.subarray(0, bytesRead);
                    } finally {
                        await handle.close();
                    }
                } catch (error) {
                    if (error?.code !== 'ENOENT') {
                        report(`failed reading ${boardPath}`)(error);
                    }
                    return null;
                }
            };
            const chunk = await readChunk();
            if (chunk === null) {
                return;
            }
            const lastNewline = chunk.lastIndexOf(0x0a);
            if (lastNewline === -1) {
                return;
            }
            offsets.set(boardPath, startOffset + lastNewline + 1);
            const candidates = decoder
                .decode(chunk.subarray(0, lastNewline + 1))
                .split('\n')
                .map((line) => parseJson(line.trim()))
                .filter((msg) => msg !== null && typeof msg === 'object')
                .map((msg) => {
                    const agent = typeof msg.agent === 'string' ? msg.agent : '';
                    const text = typeof msg.text === 'string' ? msg.text.trim() : '';
                    const isDone = agent === 'coordinator' && /^\[done\](?=$|\s|[:\-—])/iu.test(text) && !/(?:^|[\s([])(?:@[a-z0-9][a-z0-9_-]*|@#[a-z][a-z0-9-]*)(?=$|[\s.,:;!?)\]])/iu.test(text);
                    return { agent, text, isStall: /\[stall\]/iu.test(text), isDone };
                })
                .filter(({ text, isStall, isDone }) => text.length > 0 && (isStall || isDone));
            if (candidates.length === 0 || controller.signal.aborted) {
                return;
            }
            const parsed = parseJson(await readFile(join(dirname(boardPath), 'members.json'), 'utf-8').catch(() => ''));
            const subtitle = typeof parsed?.title === 'string' && parsed.title.trim().length > 0 ? parsed.title.trim() : 'Swarm';
            const members = parsed?.members && typeof parsed.members === 'object' ? parsed.members : {};
            const swarmId = dirname(dirname(dirname(relative(root, boardPath))));
            const coordinatorId = typeof members.coordinator?.conversation_id === 'string' ? members.coordinator.conversation_id : '';
            if (coordinatorId.length > 0 && coordinatorId !== swarmId) {
                return;
            }
            candidates
                .map(({ agent, text, isStall, isDone }) => {
                    const role = typeof members[agent]?.role === 'string' ? members[agent].role : '';
                    const isMonitor = role === 'monitor' || ((!role || role === 'worker') && /^monitor(?:-\d+)?$/u.test(agent));
                    const heading = [isMonitor && isStall && 'Antigravity Swarm Stall', isDone && 'Antigravity Swarm Done'].find(Boolean) ?? null;
                    return heading === null ? null : { heading, text };
                })
                .filter(Boolean)
                .forEach(({ heading, text }) => {
                    if (controller.signal.aborted) {
                        return;
                    }
                    const now = process.hrtime.bigint();
                    Array.from(cooldowns.entries())
                        .filter(([, at]) => now - at >= cooldownNs)
                        .forEach(([expired]) => {
                            cooldowns.delete(expired);
                        });
                    const key = JSON.stringify([swarmId, heading]);
                    if (now - (cooldowns.get(key) ?? 0n) < cooldownNs) {
                        return;
                    }
                    cooldowns.set(key, now);
                    const clean = text.replaceAll(/\s+/gu, ' ').trim();
                    const message = clean.length > 140 ? `${clean.slice(0, 139)}…` : clean;
                    execFile('osascript', ['-e', 'on run argv\n  display notification (item 3 of argv) with title (item 1 of argv) subtitle (item 2 of argv)\nend run', heading, subtitle, message], { signal: controller.signal }, (error, _stdout, stderr) => {
                        if (error && error.name !== 'AbortError' && error.code !== 'ABORT_ERR') {
                            const detail = typeof stderr === 'string' && stderr.trim().length > 0 ? ` (${stderr.trim()})` : '';
                            report(`osascript failed${detail}`)(error);
                        }
                    });
                });
        };
        const next = read();
        pending.set(boardPath, next);
        next.finally(() => {
            if (pending.get(boardPath) === next) {
                pending.delete(boardPath);
            }
        }).catch(report(`failed inspecting ${boardPath}`));
        return next;
    };

    const scanRoot = async (root, initial, patterns = ['*/.system_generated/swarm/board.jsonl', 'v1/*/*/*/.system_generated/swarm/board.jsonl']) => {
        const files = await Array.fromAsync(glob(patterns, { cwd: root })).catch(() => []);
        await Promise.all(files.map((rel) => inspectBoard(root, join(root, rel), initial)));
    };

    const attachRoot = async (root, initial) => {
        if (watched.has(root) || controller.signal.aborted) {
            return;
        }
        const info = await stat(root).catch(() => null);
        if (!info?.isDirectory()) {
            const ancestor = await existingAncestor(dirname(root));
            if (ancestor === null || parentWatchers.has(ancestor)) {
                return;
            }
            const watcher = watch(ancestor, { signal: controller.signal }, () => {
                Promise.all(roots.filter((candidate) => !watched.has(candidate)).map((candidate) => attachRoot(candidate, false))).catch(report(`failed attaching root under ${ancestor}`));
            });
            watcher.on('error', () => {
                parentWatchers.delete(ancestor);
            });
            parentWatchers.set(ancestor, watcher);
            return;
        }
        watched.add(root);
        await scanRoot(root, initial);
        const watcher = watch(root, { recursive: true, signal: controller.signal }, (_event, filename) => {
            if (typeof filename !== 'string') {
                scanRoot(root, false).catch(report(`failed scanning ${root}`));
                return;
            }
            const direct = /^(?<id>(?:v1\/[^/]+\/[^/]+\/[^/]+|[^./][^/]*))\/\.system_generated\/swarm(?:\/board\.jsonl)?$/u.exec(filename)?.groups?.id;
            if (direct !== undefined) {
                inspectBoard(root, join(root, direct, '.system_generated', 'swarm', 'board.jsonl'), false).catch(report(`failed inspecting ${direct}`));
                return;
            }
            const flat = /^(?<id>[^./][^/]*)(?:\/\.system_generated)?$/u.exec(filename)?.groups?.id;
            if (flat !== undefined && flat !== 'v1') {
                inspectBoard(root, join(root, flat, '.system_generated', 'swarm', 'board.jsonl'), false).catch(report(`failed inspecting ${flat}`));
                return;
            }
            if (filename === 'v1' || filename.startsWith('v1/')) {
                scanRoot(root, false, ['v1/*/*/*/.system_generated/swarm/board.jsonl']).catch(report(`failed scanning v1 under ${root}`));
            }
        });
        watcher.on('error', () => {
            watched.delete(root);
        });
        if (roots.every((candidate) => watched.has(candidate))) {
            parentWatchers.forEach((held) => {
                held.close();
            });
            parentWatchers.clear();
        }
    };

    const shutdown = () => {
        if (controller.signal.aborted) {
            return;
        }
        controller.abort();
        Promise.allSettled(pending.values())
            .finally(() => {
                process.exitCode = 0;
            })
            .catch(() => undefined);
    };

    process.once('SIGTERM', shutdown);
    process.once('SIGINT', shutdown);

    await Promise.all(roots.map((root) => attachRoot(root, true)));
    if (!controller.signal.aborted) {
        process.stdout.write(`[swarm_notifier] watching ${roots.join(', ')}\n`);
    }
}
