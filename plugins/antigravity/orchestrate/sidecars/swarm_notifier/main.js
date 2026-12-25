/// <reference types="node" />

import { execFile } from 'node:child_process';
import { constants, statSync, watch } from 'node:fs';
import { glob, open, readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, matchesGlob, resolve, sep } from 'node:path';
import process from 'node:process';
import { locks } from 'node:worker_threads';

// --- [VALUES] --------------------------------------------------------------------------

const boardTail = ['.system_generated', 'swarm', 'board.jsonl'];
const boardLayouts = [
    ['*', ...boardTail],
    ['v1', ...Array.from({ length: 3 }).fill('{*,.*}'), ...boardTail],
];
const boardPatterns = boardLayouts.map((layout) => join(...layout));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PATHS]

const parseFolder = (raw) => (typeof raw === 'string' && raw.trim() === raw && !raw.includes('\u0000') && !/[,;]/v.test(raw) && isAbsolute(raw) ? resolve(raw) : null);

const nearestFolder = (path) => (statSync(path, { throwIfNoEntry: false })?.isDirectory() ? path : nearestFolder(dirname(path)));

// --- [BOARDS]

const parseJson = (raw) => {
    try {
        return JSON.parse(raw);
    } catch {
        return null;
    }
};

const inspectBoard = (boardPath, initial = false) =>
    locks
        .request(boardPath, async () => {
            const info = statSync(boardPath, { throwIfNoEntry: false });
            const size = info?.isFile() ? info.size : 0;
            const prior = offsets.get(boardPath);
            const priorOffset = prior !== undefined && prior.dev === info?.dev && prior.ino === info?.ino && prior.offset <= size ? prior.offset : 0;
            const start = initial ? size : priorOffset;
            await using handle = size > start ? await open(boardPath, constants.O_RDONLY | constants.O_NONBLOCK) : null;
            const { buffer, bytesRead } = handle === null ? { buffer: new Uint8Array(0), bytesRead: 0 } : await handle.read({ buffer: new Uint8Array(size - start), position: start });

            const complete = buffer.subarray(0, bytesRead).lastIndexOf(0x0a) + 1;
            offsets.set(boardPath, info?.isFile() ? { dev: info.dev, ino: info.ino, offset: start + complete } : undefined);
            const candidates = decoder
                .decode(buffer.subarray(0, complete))
                .split('\n')
                .values()
                .map((line) => line.trim())
                .filter(Boolean)
                .map(parseJson)
                .filter((msg) => typeof msg?.text === 'string')
                .flatMap(({ agent, text: raw }) => {
                    const text = raw.trim();
                    const stall = /\[stall\]/iv.test(text);
                    const done = agent === 'coordinator' && /^\[done\](?=$|[\s\-:—])/iv.test(text) && !/(?:^|[\s\(\[])(?:@[0-9a-z][\w\-]*|@#[a-z][\-0-9a-z]*)(?=$|[\s!\),.:;?\]])/iv.test(text);
                    return stall || done ? [{ agent: typeof agent === 'string' ? agent : '', text, stall, done }] : [];
                })
                .toArray();

            const swarmDir = dirname(boardPath);
            const { title, members } = parseJson(candidates.length === 0 || signal.aborted ? '' : await readFile(join(swarmDir, 'members.json'), 'utf-8').catch(() => '')) ?? {};
            const subtitle = (typeof title === 'string' && title.trim()) || 'Swarm';
            const swarmId = basename(dirname(dirname(swarmDir)));
            const coordinatorId = members?.coordinator?.conversation_id;
            const isOwned = typeof coordinatorId !== 'string' || coordinatorId === '' || coordinatorId === swarmId;

            const now = performance.now();
            cooldowns
                .entries()
                .filter(([, at]) => now - at >= cooldown)
                .forEach(([expired]) => cooldowns.delete(expired));
            candidates
                .map(({ agent, text, stall, done }) => {
                    const role = members?.[agent]?.role;
                    const canInferMonitor = typeof role !== 'string' || role === '' || role === 'worker';
                    const monitorStall = stall && (role === 'monitor' || (canInferMonitor && /^monitor(?:-\d+)?$/v.test(agent)));
                    const heading = monitorStall ? 'Antigravity Swarm Stall' : 'Antigravity Swarm Done';
                    return { text, heading, key: JSON.stringify([swarmId, heading]), isNotice: monitorStall || done };
                })
                .filter(({ isNotice, key }, index, notices) => isNotice && isOwned && !signal.aborted && !cooldowns.has(key) && notices.findIndex((notice) => notice.isNotice && notice.key === key) === index)
                .forEach(({ text, heading, key }) => {
                    cooldowns.set(key, now);
                    const singleLine = text.replaceAll(/\s+/gv, ' ').trim();
                    const message = singleLine.length > 140 ? `${singleLine.slice(0, 139).replace(/[\u{D800}-\u{DBFF}]$/v, '')}…` : singleLine;
                    execFile('osascript', ['-e', 'on run argv\n  display notification (item 3 of argv) with title (item 1 of argv) subtitle (item 2 of argv)\nend run', heading, subtitle, message], { signal }, (error, _stdout, stderr) =>
                        error && error.name !== 'AbortError' && error.code !== 'ABORT_ERR' ? report(`osascript failed${typeof stderr === 'string' && stderr.trim().length > 0 ? ` (${stderr.trim()})` : ''}`)(error) : undefined,
                    );
                });
        })
        .catch(report(`failed inspecting ${boardPath}`));

const scanRoot = async (root, initial, patterns = boardPatterns) => {
    const files = await Array.fromAsync(glob(patterns, { cwd: root }));
    await Promise.all(files.map((rel) => inspectBoard(join(root, rel), initial)));
};

// --- [WATCHERS]

const replaceWatcher = (held, root, identity, start) => {
    const current = held.get(root);
    const unchanged = current?.identity === identity ? current : undefined;
    (current === unchanged ? undefined : current)?.watcher.close();
    const started = unchanged === undefined && identity !== null ? { identity, ...start() } : undefined;
    started?.watcher.on('error', (error) => {
        held.set(root, held.get(root)?.watcher === started.watcher ? undefined : held.get(root));
        started.watcher.close();
        report(`failed watching ${root}`)(error);
    });
    held.set(root, unchanged ?? started);
    return held.get(root)?.opened;
};

const refreshRoot = (root, initial) =>
    Promise.try(() => {
        const info = statSync(root, { bigint: true, throwIfNoEntry: false });
        const anchor = nearestFolder(dirname(root));
        replaceWatcher(parentWatchers, root, signal.aborted ? null : anchor, () => ({
            watcher: watch(anchor, { signal }, () => {
                refreshRoot(root, false).catch(report(`failed watching ${root}`));
            }),
        }));
        return replaceWatcher(rootWatchers, root, signal.aborted || !info?.isDirectory() ? null : (info.dev << 64n) | info.ino, () => {
            const watcher = watch(root, { recursive: true, signal }, (_event, filename) => {
                Promise.resolve(rootWatchers.get(root)?.opened)
                    .then(() => {
                        const depth = filename ? filename.split(sep).length : 0;
                        const path = join(root, filename ?? '');
                        return Promise.all(
                            (rootWatchers.get(root)?.watcher === watcher ? boardLayouts : [])
                                .values()
                                .filter((layout) => !filename || (depth <= layout.length && matchesGlob(filename, join(...layout.slice(0, depth)))))
                                .map((layout) => {
                                    const remaining = layout.slice(depth);
                                    return remaining.length > boardTail.length ? scanRoot(path, false, join(...remaining)) : inspectBoard(join(path, ...remaining));
                                }),
                        );
                    })
                    .catch(report(`failed scanning ${root}`));
            });
            return { watcher, opened: scanRoot(root, initial) };
        });
    }).catch(report(`failed watching ${root}`));

// --- [DIAGNOSTICS]

const report = (context) => (error) => {
    process.stderr.write(`[swarm_notifier] ${context}: ${Error.isError(error) ? error.message : JSON.stringify(error)}\n`);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [SETTINGS]

const rawCooldown = Number(process.env.SWARM_NOTIFIER_COOLDOWN_MS);
const cooldown = Number.isFinite(rawCooldown) && rawCooldown > 0 ? Math.round(rawCooldown) : 30_000;
const execDir = parseFolder(process.env.ANTIGRAVITY_EXECUTABLE_DATA_DIR);
const execParent = execDir === null ? undefined : /^(?<parent>.*)\/sidecar_data(?:\/|$)/v.exec(execDir)?.groups?.parent;
const roots =
    process.platform === 'darwin'
        ? [...new Set([parseFolder(process.env.ANTIGRAVITY_SIDECAR_APP_DATA_DIR), execParent === '' ? '/' : execParent].flatMap((dir) => (dir ? [join(dir, 'brain')] : [])).concat(['antigravity', 'antigravity-cli', 'antigravity-ide'].map((name) => join(homedir(), '.gemini', name, 'brain'))))]
        : [];

// --- [STATE]

const decoder = new TextDecoder();
const controller = new AbortController();
const { signal } = controller;
const offsets = new Map();
const cooldowns = new Map();
const rootWatchers = new Map();
const parentWatchers = new Map();

// --- [SIGNALS]

process.once('SIGTERM', () => controller.abort());
process.once('SIGINT', () => controller.abort());

// --- [ENTRY_POINTS] --------------------------------------------------------------------

await Promise.all(roots.map((root) => refreshRoot(root, true)));
process.stdout.write(signal.aborted || roots.length === 0 ? '' : `[swarm_notifier] watching ${roots.join(', ')}\n`);
