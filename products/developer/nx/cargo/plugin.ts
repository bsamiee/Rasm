import { join, posix, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { type CreateNodesResultArray, hashArray } from '@nx/devkit';
import { getNamedInputs, hashObject } from '@nx/devkit/internal';
import { globbed, inside } from '@rasm/nx/files';
import { caching, infer } from '@rasm/nx/inference';
import { Array, Effect, FileSystem, Function, flow, identity, Option, Record, Schema, Struct } from 'effect';
import { inferProject } from '#/targets';
import { CLIPPY, CONFIG, DENY, Environment, MANIFEST, type Member, NEXTEST, type Reading, resolved, workspaces } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONFIGURED = [...CONFIG, ...CLIPPY, NEXTEST, ...Object.values(DENY).flat()].map((file) => `**/${file}`);
const LAYOUT = ['src/{main,lib}.rs', '{src/bin,examples,tests,benches}/{*.rs,*/main.rs}', 'build.rs', '{README,README.md,README.txt}'] as const;
const PANICKING = /\bpanic\s*=\s*"/u;

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes, createDependencies } = infer(import.meta.url, `**/${MANIFEST}`, Schema.Struct({}), function* (manifests, _, workspace) {
    const { workspaceRoot, holds } = workspace;
    const [configured, stated] = yield* Effect.all([globbed(workspaceRoot, CONFIGURED), Environment], { concurrency: 'unbounded' });
    const files = new Set([...manifests, ...configured]);
    const pass = yield* workspace.caching<{ readonly sources: readonly string[]; readonly readings: readonly Reading[]; readonly failures: readonly [string, Error][] }>({
        modules: [import.meta.resolve('#/workspace')],
        extra: () => Effect.map(globbed(workspaceRoot, Array.cartesianWith(manifests.map(posix.dirname), LAYOUT, posix.join)), (laid) => [...laid, hashObject(stated), platform, arch]),
        keep: ({ failures }) => failures.length === 0,
    });
    const { readings, failures } = yield* pass.recall(
        hashArray([...manifests]),
        Effect.map(workspaces(workspaceRoot, manifests, files), (read) => {
            const [succeeded, failed] = Array.partition(read, identity);
            return { sources: [...manifests, ...CONFIGURED], readings: succeeded, failures: failed };
        }),
    );
    workspace.failures.push(...failures);
    const roots = Array.dedupe(readings.flatMap(({ metadata }) => metadata.packages.map(({ manifest_path }) => posix.dirname(manifest_path)))).toSorted((left, right) => right.length - left.length);
    const sources = roots.map((root) => posix.join(root, '**/*.rs'));
    const scanning = yield* caching<{ readonly sources: readonly string[]; readonly panicking: readonly string[] }>({ name: 'cargo-cfg.hash', modules: [import.meta.url] });
    const { panicking } = yield* scanning.recall(
        hashArray(sources),
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const read = yield* globbed(workspaceRoot, sources);
            const texts = yield* Effect.forEach(read, (file) => fs.readFileString(join(workspaceRoot, file)), { concurrency: 'unbounded' });
            const tested = Array.zip(read, texts).filter(([, text]) => PANICKING.test(text));
            return { sources, panicking: Array.dedupe(Array.getSomes(tested.map(([file]) => Array.findFirst(roots, flow(inside, Function.apply(file)))))) };
        }),
    );
    const resolutions = readings.map((reading) => resolved(reading, files, new Set(panicking)));
    yield* workspace.link(() => resolutions.flatMap(Struct.get('dependencies')));
    return resolutions.map((resolution): CreateNodesResultArray[number] => {
        const members = new Map<string, Option.Option<Member>>([...[resolution.root].filter(holds).map((root) => [root, Option.none()] as const), ...resolution.members.map((member) => [member.root, Option.some(member)] as const)]);
        return [posix.join(resolution.root, MANIFEST), { projects: Record.fromIterableWith(members, ([root, member]) => [root, inferProject(resolution, member, getNamedInputs(resolve(workspaceRoot, root), workspace)['default'])]) }];
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
