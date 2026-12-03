import { execFileSync } from 'node:child_process';
import { isAbsolute, posix, relative, resolve } from 'node:path';
import type { ConformanceViolation, ReadOnlyConformanceTree } from '@nx/conformance';
import { getOutputsForTargetAndConfiguration, normalizePath, type ProjectGraph, type Task } from '@nx/devkit';
import { createTaskId } from '@nx/devkit/internal';
import { above, below, inside } from '@rasm/nx/inference';
import { Array, Formatter, Glob, Record, Result, Struct } from 'effect';
import { getFilesForOutputsBatch, matchOutputPaths } from 'nx/src/native';
import type { DependencyOverrides } from 'nx/src/tasks-runner/create-task-graph';
import { locateGitDir } from 'nx/src/utils/git-utils';
import { isGlobPattern } from 'nx/src/utils/globs';
import { createAncestorAwareIgnoreChecker, createIgnoreChainResolver } from 'nx/src/utils/ignore';

// --- [OPERATIONS] ----------------------------------------------------------------------

const outputBase = (output: string) => {
    const { root } = posix.parse(output);
    const literal = Array.takeWhile(output.slice(root.length).split('/'), (segment) => !isGlobPattern(segment) && Glob.escape(segment) === segment).join('/');
    const normalized = posix.normalize(root + literal);
    return normalized === root ? normalized : normalized.replace(/\/$/u, '');
};

const outputOwnership = (tree: ReadOnlyConformanceTree, projectGraph: ProjectGraph, cached: readonly Pick<Task, 'id' | 'target'>[], overrides: DependencyOverrides): ConformanceViolation[] => {
    const readIgnore = (file: string) => (tree.exists(file) ? tree.read(file, 'utf-8') : null);
    const ignored = createAncestorAwareIgnoreChecker(createIgnoreChainResolver(readIgnore, ['.gitignore'], true));
    const captures = cached.flatMap(({ id, target: { project, target, configuration: selected } }) => {
        const node = projectGraph.nodes[project];
        const configuration = node?.data.targets?.[target];
        if (node === undefined || configuration === undefined) {
            return [];
        }
        const declared = [undefined, ...Record.keys(configuration.configurations ?? {})].map((named) => ({ named, forwarded: {}, from: undefined }));
        const edged = (overrides[id] ?? []).map(({ from, overrides: forwarded }) => ({ named: selected, forwarded, from }));
        const resolved = [...declared, ...edged].map(({ named, forwarded, from }) => ({
            owner: createTaskId(project, target, undefined),
            project,
            label: [createTaskId(project, target, named), ...(from === undefined ? [] : [`(via ${from})`])].join(' '),
            paths: getOutputsForTargetAndConfiguration({ project, target, ...(named === undefined ? {} : { configuration: named }) }, forwarded, node),
        }));
        return Array.dedupeWith(resolved, (left, right) => left.paths.length === right.paths.length && left.paths.every((output, index) => output === right.paths[index]));
    });
    const outputs = captures.flatMap(({ paths, ...capture }) => {
        const excluded = paths.filter((path) => path.startsWith('!'));
        return paths
            .filter((path) => !path.startsWith('!'))
            .map((path) => {
                const output = isAbsolute(path) && inside(tree.root)(path) ? posix.normalize(normalizePath(relative(tree.root, path))) : path;
                const base = outputBase(output);
                return { ...capture, output, base, literal: posix.normalize(output) === base, excluded };
            });
    });
    const checked = outputs.filter(({ base }) => !isAbsolute(base) && inside('.')(base));
    const uncertain = checked.filter(({ literal, excluded }) => !literal || excluded.length > 0);
    const bases = new Set(uncertain.map(Struct.get('base')));
    const ancestors = new Set(uncertain.flatMap(({ base }) => above(base)));
    const patterns = checked.filter(({ base }) => ancestors.has(base) || above(base).some((folder) => bases.has(folder)));
    const entries = patterns.map(({ output, excluded }) => [output, ...excluded]);
    const matched = Result.match(
        Result.try(() => getFilesForOutputsBatch(tree.root, entries)),
        {
            onSuccess: (files) => files.map(Result.succeed),
            onFailure: () => entries.map((entry) => Result.try(() => getFilesForOutputsBatch(tree.root, [entry])[0] ?? [])),
        },
    );
    const materialized = new Map(Array.zip(patterns, matched));
    const failed = new Set(Array.filterMap([...materialized], ([entry, result]) => Result.map(Result.flip(result), () => entry)));
    const valid = checked.filter((entry) => !failed.has(entry));
    const indexed =
        valid.length > 0 && locateGitDir(tree.root) !== null
            ? Result.try(() =>
                  execFileSync('git', ['ls-files', '--cached', '--ignored', '--exclude-per-directory=.gitignore', '--deduplicate', '-z'], { cwd: tree.root, encoding: 'utf-8', stdio: ['ignore', 'pipe', 'pipe'], windowsHide: true })
                      .split('\0')
                      .filter(Boolean),
              )
            : Result.succeed([]);
    const tracked = Result.match(indexed, {
        onFailure: (cause) => [{ workspaceViolation: true, message: `Git could not list tracked files covered by .gitignore. ${Error.isError(cause) ? cause.message : Formatter.format(cause)}` }],
        onSuccess: (paths) => {
            const parents = new Set(paths.flatMap(above));
            return Array.dedupeWith(
                valid
                    .filter(({ base }) => parents.has(base))
                    .flatMap(({ project, label, output, excluded }) => {
                        const included = matchOutputPaths([output, ...excluded], paths);
                        return paths.filter((_, index) => included[index] === true).map((path) => ({ sourceProject: project, message: `${label} writes ${path}, which Git tracks despite .gitignore and a replay can replace, exclude it from the outputs` }));
                    }),
                (left, right) => left.sourceProject === right.sourceProject && left.message === right.message,
            );
        },
    });
    const unconditional = valid.filter(({ excluded }) => excluded.length === 0);
    const exact = Array.groupBy(unconditional, Struct.get('output'));
    const folders = Array.groupBy(unconditional.filter(Struct.get('literal')), Struct.get('base'));
    const literals = Array.groupBy(
        valid.filter(Struct.get('literal')).flatMap((entry) => above(entry.base).map((folder) => ({ entry, folder }))),
        Struct.get('folder'),
    );
    const files = Array.groupBy(
        [...materialized].flatMap(([entry, result]) => Result.getOrElse(result, Array.empty<string>).map((file) => ({ entry, file }))),
        Struct.get('file'),
    );
    type Output = (typeof checked)[number];
    const overlaps = new Map<Output, Set<Output>>();
    const addOverlap = (outer: Output, inner: Output) => {
        if (outer.owner !== inner.owner) {
            overlaps.set(outer, (overlaps.get(outer) ?? new Set()).add(inner));
        }
    };
    unconditional.forEach((inner) => {
        const parents = above(inner.base).flatMap((folder) => folders[folder] ?? []);
        [...parents, ...(exact[inner.output] ?? [])].forEach((outer) => {
            addOverlap(outer, inner);
        });
    });
    uncertain
        .filter((entry) => !failed.has(entry))
        .forEach((outer) => {
            const candidates = literals[outer.base] ?? [];
            const included = matchOutputPaths(
                [outer.output, ...outer.excluded],
                candidates.map(({ entry }) => entry.base),
            );
            candidates.forEach(({ entry }, index) => {
                if (included[index] === true && matchOutputPaths([entry.output, ...entry.excluded], [entry.base])[0] === true) {
                    addOverlap(outer, entry);
                }
            });
        });
    Object.values(files).forEach((matches) => {
        matches.forEach(({ entry: outer }) => {
            matches.forEach(({ entry: inner }) => {
                addOverlap(outer, inner);
            });
        });
    });
    const unignoredOutput = (path: string) => !below('.')(path) || !(tree.isFile(path) ? ignored.isIgnoredFile(path) : ignored.isIgnoredDirectory(path));
    return [
        ...tracked,
        ...captures.filter(({ paths }) => paths.length > 0 && paths.every((output) => output.startsWith('!'))).map(({ project, label }) => ({ sourceProject: project, message: `${label} declares only negative outputs and can restore unrelated workspace files, declare the positive output paths` })),
        ...outputs.filter(({ base }) => !inside(tree.root)(resolve(tree.root, base))).map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base} outside the workspace, write it under an ignored folder inside` })),
        ...checked.flatMap((entry) => {
            const { project, label, base, literal, excluded } = entry;
            const result = materialized.get(entry) ?? Result.succeed([]);
            return Result.match(result, {
                onFailure: (cause) => [{ sourceProject: project, message: `${label} has invalid outputs. ${Error.isError(cause) ? cause.message : Formatter.format(cause)}` }],
                onSuccess: (paths) =>
                    (literal && excluded.length === 0 ? [base].filter(unignoredOutput) : paths.filter((path) => !ignored.isIgnoredFile(path))).map((path) => ({
                        sourceProject: project,
                        message: `${label} writes ${path}, which git does not ignore, so a replay can delete workspace files there, write it under an ignored folder`,
                    })),
            });
        }),
        ...overlaps.entries().flatMap(([outer, related]) => related.values().map((inner) => ({ sourceProject: outer.project, message: `${outer.label} writes ${outer.output}, which holds ${inner.output} of ${inner.label}` }))),
    ];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { outputOwnership };
