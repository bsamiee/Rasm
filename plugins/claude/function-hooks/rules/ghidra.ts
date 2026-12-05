import { Policy } from '@rasm/agent-policy/policy';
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

const ghidra = new Policy({
    'ghidra.copy': {
        program: 'cp',
        aliases: ['rsync', 'ditto'],
        decide: Effect.fnUntraced(function* (copy, { path }) {
            const sources = Array.dedupe(Array.getSomes(copy.reads.map(({ text }) => text)));
            const inside = yield* Effect.forEach(sources, listProjects);
            const copied = Array.zipWith(sources, inside, (source, projects) => [...(PROJECT_FILE.test(source) ? [source] : []), ...projects.map((project) => `${project}.gpr`)]);
            return Array.dedupe(copied.flat()).map((file) => Policy.Verdict.Deny({ subject: copy.label, reason: `copies Ghidra project ${path.basename(file)}, which a run can be writing`, values: { instead: 'read it through its Serve process' } }));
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
            return Array.dedupeWith(deleted, ([left], [right]) => left.lock === right.lock).map(([{ project, lock }]) => Policy.Verdict.Deny({ subject: `deleting ${lock}`, reason: 'a run can hold it', values: { instead: `read its holder's pid from lsof -t ${project}.lock~, a lock nothing holds blocks nothing` } }));
        }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ghidra };
