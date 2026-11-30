import type { Table } from '@rasm/agent-policy/policy';
import { Array, Effect, FileSystem, Glob, Option, Path } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECT_FILE = /\.(?:gpr|rep)(?:\/|$)/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const listProjects = Effect.fnUntraced(function* (folder: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const entries = yield* Effect.orElseSucceed(fs.readDirectory(folder), Array.empty<string>);
    return entries.filter((entry) => entry.endsWith('.gpr')).map((entry) => path.join(folder, entry.slice(0, -'.gpr'.length)));
});

// --- [RULES] ---------------------------------------------------------------------------

const ghidra: Table = {
    'ghidra.copy': {
        program: 'cp',
        aliases: ['rsync', 'ditto'],
        decide: Effect.fnUntraced(function* (copy, { path }) {
            const sources = Array.dedupe(Array.getSomes(copy.reads.map(({ text }) => text)));
            const inside = yield* Effect.forEach(sources, listProjects);
            const copied = Array.zipWith(sources, inside, (source, projects) => [...(PROJECT_FILE.test(source) ? [source] : []), ...projects.map((project) => `${project}.gpr`)]);
            return Array.dedupe(copied.flat()).map((file) => ({ subject: copy.label, deny: `copies the Ghidra project ${path.basename(file)}, which a running Ghidra rewrites under its lock`, values: { instead: "read it through the project's Serve.java" } }));
        }),
    },
    'ghidra.lock': {
        action: 'Shell',
        decide: Effect.fnUntraced(function* (_, { invocations, path }) {
            const removals = invocations.flatMap((invocation) => {
                const names = invocation.runs('find') ? Array.getSomes(invocation.values('-name', '-iname').map(({ text }) => text)).map((name) => Glob.make(name)) : [];
                return invocation.deletes.map((field) => ({ field, names }));
            });
            const folders = Array.dedupe(removals.map(({ field }) => Option.match(field.text, { onSome: (text) => path.dirname(text), onNone: () => (field.prefix.endsWith('/') ? path.resolve(field.prefix) : path.dirname(field.prefix)) })));
            const projects = (yield* Effect.forEach(folders, listProjects)).flat();
            const locks = projects.flatMap((project) => [`${project}.lock`, `${project}.lock~`].map((lock) => ({ project, lock })));
            const deleted = Array.cartesian(locks, removals).filter(([{ lock }, { field, names }]) => Option.contains(field.matches(lock), true) && names.every((name) => Glob.match(name, path.basename(lock))));
            return Array.dedupeWith(deleted, ([left], [right]) => left.lock === right.lock).map(([{ project, lock }]) => ({ subject: `deleting ${lock}`, deny: `drops the lock of the Ghidra project ${project}.gpr while a run may hold it`, values: { instead: `run lsof -t ${lock} to find the run that holds it` } }));
        }),
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ghidra };
