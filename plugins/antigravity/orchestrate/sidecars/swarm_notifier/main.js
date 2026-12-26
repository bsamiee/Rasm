import { Buffer } from 'node:buffer';
import { execFile } from 'node:child_process';
import { constants, statSync, watch } from 'node:fs';
import { glob, open, readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, matchesGlob, resolve, sep } from 'node:path';
import process from 'node:process';
import { promisify } from 'node:util';
import { locks } from 'node:worker_threads';

// --- [VALUES] --------------------------------------------------------------------------

const tail = ['.system_generated', 'swarm', 'board.jsonl'];
const layouts = [
    ['*', ...tail],
    ['v1', '{*,.*}', '{*,.*}', '{*,.*}', ...tail],
];
const notify = promisify(execFile);
const controller = new AbortController();
const { signal } = controller;
const offsets = new Map();
const observers = new Map();

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NOTICES]

const report = (context) => (error) => {
    const details = error.stderr?.trim();
    const message = `[swarm_notifier] ${context}: ${details || error.message}\n`;
    return !signal.aborted && error.code !== 'ENOENT' && process.stderr.write(message);
};

const parse = (line) => {
    try {
        return JSON.parse(line);
    } catch {
        return null;
    }
};

const messages = (chunk) =>
    chunk
        .split('\n')
        .values()
        .filter(Boolean)
        .map(parse)
        .filter((item) => typeof item?.text === 'string')
        .map((item) => {
            const { agent } = item;
            const text = item.text.trim();
            const stall = /\[stall\]/iv.test(text);
            const done = agent === 'coordinator' && /^\[done\](?=$|[\s\-:—])/iv.test(text) && !/(?:^|[\s\(\[])(?:@[0-9a-z][\w\-]*|@#[a-z][\-0-9a-z]*)(?=$|[\s!\),.:;?\]])/iv.test(text);
            return { agent, text, stall, done };
        })
        .filter(({ stall, done }) => stall || done)
        .toArray();

const notices = async (folder, candidates) => {
    const swarm = basename(dirname(dirname(folder)));
    const data = candidates.length && !signal.aborted && (await readFile(join(folder, 'members.json'), 'utf-8').catch(() => ''));
    const { title, members } = parse(data) ?? {};
    const subtitle = (typeof title === 'string' && title.trim()) || 'Swarm';
    const owner = members?.coordinator?.conversation_id;
    const owned = typeof owner !== 'string' || !owner || owner === swarm;
    const monitor = ({ agent }) => {
        const role = members?.[agent]?.role;
        return role === 'monitor' || ((typeof role !== 'string' || !role || role === 'worker') && /^monitor(?:-\d+)?$/v.test(agent));
    };
    const now = performance.now();
    const listeners = topics.filter(({ sent }) => owned && !signal.aborted && (sent.get(swarm) ?? -Infinity) <= now);
    listeners
        .map((topic) => ({ ...topic, first: candidates.find((item) => topic.accepts(item, monitor)) }))
        .filter(({ first }) => first)
        .forEach(({ heading, sent, first }) => {
            const expired = sent.keys().filter((key) => sent.get(key) <= now);
            expired.forEach((key) => {
                sent.delete(key);
            });
            sent.set(swarm, now + cooldown);
            const line = first.text.replaceAll(/\s+/gv, ' ');
            const body = (line.length > 140 && `${line.slice(0, 139).replace(/[\u{D800}-\u{DBFF}]$/v, '')}…`) || line;
            notify('osascript', ['-e', 'on run argv\n  display notification (item 3 of argv) with title (item 1 of argv) subtitle (item 2 of argv)\nend run', heading, subtitle, body], { signal }).catch(report('osascript failed'));
        });
};

// --- [BOARDS]

const resume = ({ dev, ino, size }, prior) => (prior?.dev === dev && prior.ino === ino && prior.offset <= size && prior.offset) || 0;

const inspect = (path, position) =>
    locks
        .request(path, async () => {
            await using file = await open(path, constants.O_RDONLY | constants.O_NONBLOCK);
            const info = await file.stat();
            const start = position(info, offsets.get(path));
            const { buffer, bytesRead } = await file.read({ buffer: Buffer.alloc((info.isFile() && info.size - start) || 0), position: start });
            const end = buffer.subarray(0, bytesRead).lastIndexOf(0x0a) + 1;
            offsets.set(path, { dev: info.dev, ino: info.ino, offset: start + end });
            await notices(dirname(path), messages(buffer.toString('utf-8', 0, end)));
        })
        .catch(report(`failed inspecting ${path}`));

const scan = async (root, position, filename = '') => {
    const parts = filename.split(sep).filter(Boolean);
    const remaining = layouts.filter((layout) => !filename || (parts.length <= layout.length && matchesGlob(filename, join(...layout.slice(0, parts.length))))).map((layout) => layout.slice(parts.length));
    const cwd = join(root, ...parts);
    const fixed = remaining.filter((suffix) => suffix.length <= tail.length).map((suffix) => join(cwd, ...suffix));
    const patterns = remaining.filter((suffix) => suffix.length > tail.length).map((suffix) => join(...suffix));
    const found = await Array.fromAsync(glob(patterns, { cwd }), (path) => join(cwd, path));
    await Promise.all([...fixed, ...found].map((path) => inspect(path, position)));
};

// --- [WATCHERS]

const stat = (path) => statSync(path, { bigint: true, throwIfNoEntry: false });

const anchor = (path) => (stat(path)?.isDirectory() && path) || anchor(dirname(path));

const refresh = (position = resume) =>
    Promise.try(() => {
        signal.throwIfAborted();
        const parents = new Set(roots.map((root) => anchor(dirname(root))));
        const branches = roots.map((root) => ({ root, info: stat(root) })).filter(({ info }) => info?.isDirectory());
        const attach = (root) => {
            const watcher = watch(root, { signal, recursive: true }, (_event, filename) => {
                opened.then(() => scan(root, resume, filename ?? '')).catch(report(`failed scanning ${root}`));
            });
            const opened = scan(root, position);
            return { watcher, opened };
        };
        const discover = () => {
            refresh();
        };
        const wanted = new Map([...parents.values().map((root) => [root, () => ({ watcher: watch(root, { signal }, discover) })]), ...branches.map(({ root, info }) => [(info.dev << 64n) | info.ino, () => attach(root)])]);
        const start = ([key, create]) =>
            observers.getOrInsertComputed(key, () => {
                const entry = create();
                entry.watcher.once('error', report(`failed watching ${key}`)).once('close', () => {
                    observers.delete(key);
                });
                return entry;
            }).opened;
        new Set(observers.keys()).difference(wanted).forEach((key) => observers.get(key).watcher.close());
        return Promise.all(wanted.entries().map(start));
    }).catch(report('failed watching swarm roots'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const cooldown = Math.round([Number(process.env.SWARM_NOTIFIER_COOLDOWN_MS), 30_000].find((ms) => Number.isFinite(ms) && ms > 0));
const topics = [
    { heading: 'Antigravity Swarm Stall', sent: new Map(), accepts: (item, monitor) => item.stall && monitor(item) },
    { heading: 'Antigravity Swarm Done', sent: new Map(), accepts: (item, monitor) => item.done && !(item.stall && monitor(item)) },
];
const configured = (path) => path && path.trim() === path && !/[\0,;]/v.test(path) && isAbsolute(path) && resolve(path);
const parent = /^(?<base>.*\/)sidecar_data(?:\/|$)/v.exec(configured(process.env.ANTIGRAVITY_EXECUTABLE_DATA_DIR))?.groups.base;
const standard = ['antigravity', 'antigravity-cli', 'antigravity-ide'].map((name) => join(homedir(), '.gemini', name));
const roots = [...new Set([configured(process.env.ANTIGRAVITY_SIDECAR_APP_DATA_DIR), parent, ...standard].filter((path) => process.platform === 'darwin' && path).map((path) => resolve(path, 'brain')))];

// --- [ENTRY_POINTS] --------------------------------------------------------------------

process.once('SIGTERM', () => controller.abort());
process.once('SIGINT', () => controller.abort());
await refresh(({ size }) => size);
process.stdout.write((roots.length && !signal.aborted && `[swarm_notifier] watching ${roots.join(', ')}\n`) || '');
