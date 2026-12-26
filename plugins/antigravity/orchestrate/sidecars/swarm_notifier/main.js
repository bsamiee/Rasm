import { Buffer } from 'node:buffer';
import { execFile } from 'node:child_process';
import { constants, statSync, watch } from 'node:fs';
import { glob, open, readFile, stat } from 'node:fs/promises';
import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, matchesGlob, relative, resolve, sep } from 'node:path';
import process from 'node:process';
import { promisify } from 'node:util';
import { locks } from 'node:worker_threads';

// --- [VALUES] --------------------------------------------------------------------------

const board = ['.system_generated', 'swarm', 'board.jsonl'];
const layouts = [
    ['*', ...board],
    ['v1', '{*,.*}', '{*,.*}', '{*,.*}', ...board],
];
const controller = new AbortController();
const { signal } = controller;
const notify = promisify(execFile);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NOTICES]

const report =
    (subject, absent = ['ENOENT', 'ENOTDIR', 'EISDIR']) =>
    (error) => {
        const message = error.stderr?.trim() || error.message;
        return !signal.aborted && !absent.includes(error.code) && process.stderr.write(`[swarm_notifier] ${subject}: ${message}\n`);
    };

const decode = (text) => {
    try {
        return JSON.parse(text);
    } catch {
        return null;
    }
};

const stall = ({ text }) => /\[stall\]/iv.test(text);
const done = ({ agent, text }) => agent === 'coordinator' && /^\[done\](?=$|[\s\-:—])/iv.test(text) && !/(?:^|[\s\(\[])(?:@[0-9a-z][\w\-]*|@#[a-z][\-0-9a-z]*)(?=$|[\s!\),.:;?\]])/iv.test(text);
const monitorStall = (post, members) => {
    const role = members?.[post.agent]?.role;
    return stall(post) && (role === 'monitor' || ((typeof role !== 'string' || !role || role === 'worker') && /^monitor(?:-\d+)?$/v.test(post.agent)));
};

const deliver = async ({ path, posts }) => {
    const folder = dirname(path);
    const swarm = basename(dirname(dirname(folder)));
    const roster = join(folder, 'members.json');
    const data = await readFile(roster, { encoding: 'utf-8', signal }).catch(report(`reading ${roster}`));
    const { title, members } = decode(data) ?? {};
    const owner = members?.coordinator?.conversation_id;
    const subtitle = (typeof title === 'string' && title.trim()) || 'Swarm';
    const now = performance.now();
    topics
        .filter(({ sent }) => !signal.aborted && (typeof owner !== 'string' || !owner || owner === swarm) && (sent.get(swarm) ?? -Infinity) <= now)
        .map((topic) => ({ ...topic, index: posts.findIndex((post) => topic.accepts(post, members)) }))
        .filter(({ index }) => index >= 0)
        .sort((left, right) => left.index - right.index)
        .forEach(({ heading, sent, index }) => {
            sent.entries()
                .filter(([, until]) => until <= now)
                .forEach(([key]) => sent.delete(key));
            sent.set(swarm, now + cooldown);
            const line = posts[index].text.replaceAll(/\s+/gv, ' ');
            const excerpt = [line, `${line.slice(0, 139).replace(/[\u{D800}-\u{DBFF}]$/v, '')}…`].find((text) => text.length <= 140);
            notify('osascript', ['-e', 'on run argv\n  display notification (item 3 of argv) with title (item 1 of argv) subtitle (item 2 of argv)\nend run', heading, subtitle, excerpt], { signal }).catch(report('osascript failed', []));
        });
};

// --- [BOARDS]

const identity = ({ dev, ino, birthtimeNs }) => `${dev}:${ino}:${birthtimeNs}`;
const follow = (root) => {
    const offsets = new Map();
    const baseline = async (path) => {
        const info = await stat(path, { bigint: true });
        offsets.set(path, { key: identity(info), offset: Number(info.size) });
    };
    const inspect = async (path) => {
        await using file = await open(path, constants.O_RDONLY | constants.O_NONBLOCK);
        const info = await file.stat({ bigint: true });
        const key = identity(info);
        const size = Number(info.size);
        const start = [offsets.get(path), { key, offset: 0 }].find((cursor) => cursor?.key === key && cursor.offset <= size).offset;
        const { buffer, bytesRead } = await file.read({ buffer: Buffer.allocUnsafe(size - start), position: start });
        const end = buffer.subarray(0, bytesRead).lastIndexOf(0x0a) + 1;
        offsets.set(path, { key, offset: start + end });
        const complete = buffer.toString('utf-8', 0, end);
        const messages = complete.matchAll(/[^\n]+/gv).map(([line]) => decode(line));
        const entries = messages.filter((post) => typeof post?.agent === 'string' && typeof post.text === 'string');
        const posts = entries.map(({ agent, text }) => ({ agent, text: text.trim() })).filter((post) => stall(post) || done(post));
        return { path, posts: posts.toArray() };
    };
    const scan = (consume, changed = '') =>
        locks.request(root, { signal }, async () => {
            const parts = changed.split(sep).filter(Boolean);
            const cwd = join(root, ...parts);
            const suffixes = layouts.filter((layout) => !changed || matchesGlob(changed, join(...layout.slice(0, parts.length)))).map((layout) => layout.slice(parts.length));
            const direct = suffixes.filter((suffix) => suffix.length <= board.length).map((suffix) => join(cwd, ...suffix));
            const patterns = suffixes.filter((suffix) => suffix.length > board.length).map((suffix) => join(...suffix));
            const others = await Promise.all(patterns.map((pattern) => Array.fromAsync(glob(pattern, { cwd }), (match) => join(cwd, match))));
            signal.throwIfAborted();
            const batches = await Promise.all([...direct, ...others.flat()].map((path) => consume(path).catch(report(`reading ${path}`))));
            await Promise.all(batches.filter((batch) => batch?.posts?.length).map(deliver));
        });

    const parent = dirname(root);
    const ancestors = parent.split(sep).map((_, level) => resolve(parent, '../'.repeat(level)));
    const watchers = new Map();
    const scanners = new Map([[parent, scan]]);
    const connect = (path, key, consume) => {
        const read = scanners.get(path);
        const issue = report(`watching ${path}`);
        const discover = () => refresh().then(() => read?.(inspect));
        const routes = new Map([
            [relative(path, root).split(sep, 1)[0], (suffix) => read?.(inspect, suffix) ?? refresh()],
            ['', discover],
            [basename(path), discover],
        ]);
        const ignore = (name) => !routes.has(name.split(sep, 1)[0]);
        const watcher = watch(path, { signal, recursive: Boolean(read), ignore }, (_event, name) => {
            const [head, ...suffix] = (name ?? '').split(sep);
            ready.then(() => watchers.get(key)?.routes.get(head)?.(suffix.join(sep))).catch(issue);
        });
        watcher.once('error', (error) => {
            watchers.delete(key);
            issue(error);
            refresh();
        });
        watchers.forEach((entry) => {
            entry.watcher.close();
        });
        watchers.clear();
        const ready = Promise.try(() => read?.(consume)).catch(issue);
        return { watcher, routes, ready };
    };
    const refresh = (consume = inspect) =>
        Promise.try(() => {
            signal.throwIfAborted();
            const target = ancestors
                .values()
                .map((path) => ({ path, info: statSync(path, { bigint: true, throwIfNoEntry: false }) }))
                .find(({ info }) => info?.isDirectory());
            const key = identity(target.info);
            return watchers.getOrInsertComputed(key, () => connect(target.path, key, consume)).ready;
        }).catch(report(`following ${root}`));
    return refresh(baseline);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const cooldown = Math.round([Number(process.env.SWARM_NOTIFIER_COOLDOWN_MS), 30_000].find((ms) => Number.isFinite(ms) && ms > 0));
const topics = [
    { heading: 'Antigravity Swarm Stall', accepts: monitorStall, sent: new Map() },
    { heading: 'Antigravity Swarm Done', accepts: (post, members) => done(post) && !monitorStall(post, members), sent: new Map() },
];
const folder = (path) => path && path.trim() === path && isAbsolute(path) && !/[\0,;]/v.test(path) && resolve(path);
const storage = /^(?<base>.*\/)sidecar_data(?:\/|$)/v.exec(folder(process.env.ANTIGRAVITY_EXECUTABLE_DATA_DIR))?.groups.base;
const standard = ['antigravity', 'antigravity-cli', 'antigravity-ide'].map((name) => join(homedir(), '.gemini', name));
const roots = new Set([folder(process.env.ANTIGRAVITY_SIDECAR_APP_DATA_DIR), storage, ...standard].filter(Boolean).map((path) => resolve(path, 'brain')));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const listen = async () => {
    process.once('SIGTERM', () => controller.abort());
    process.once('SIGINT', () => controller.abort());
    await Promise.all(roots.values().map(follow));
    signal.throwIfAborted();
    process.stdout.write(`[swarm_notifier] watching ${roots.values().join(', ')}\n`);
};
await { darwin: listen }[process.platform]?.().catch(report('starting'));
