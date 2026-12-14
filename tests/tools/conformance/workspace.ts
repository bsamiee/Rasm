import { Buffer } from 'node:buffer';
import { mkdirSync, mkdtempDisposableSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, posix } from 'node:path';
import { cwd } from 'node:process';
import { type ConformanceRule, type ConformanceRuleContext, ReadOnlyConformanceTree, WritableConformanceTree } from '@nx/conformance';
import { convertToReadOnly } from '@nx/conformance/testing';
import { Array, Effect, Formatter, Match, Option, Order, Predicate, Record, Struct, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type ProjectGraph = ConformanceRuleContext['projectGraph'];
type ProjectNode = ProjectGraph['nodes'][string];

interface ProjectFixture extends Omit<ProjectNode['data'], 'root'> {
    readonly root?: string;
    readonly type?: ProjectNode['type'];
    readonly projectFiles?: readonly string[];
    readonly depsItCreates?: readonly (string | readonly [target: string, type: 'static' | 'dynamic' | 'implicit'])[];
}

interface WorkspaceFixture {
    readonly projects: Record.ReadonlyRecord<string, ProjectFixture>;
    readonly files?: Record.ReadonlyRecord<string, unknown>;
    readonly directories?: readonly string[];
    readonly externalNodes?: Record.ReadonlyRecord<string, NonNullable<ProjectGraph['externalNodes']>[string]>;
    readonly root?: string;
    readonly setup?: (root: string) => void;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalizeVirtual = (filePath: string): string => {
    const cleaned = posix.normalize(filePath.replaceAll('\\', '/')).replace(/^\.\//u, '').replace(/^\/+/u, '').replace(/\/$/u, '');
    return cleaned === '.' ? '' : cleaned;
};

const ancestorsOf = (filePath: string): readonly string[] =>
    Array.unfold(filePath, (current) => {
        const parent = posix.dirname(current);
        return parent === '.' || parent === current ? Option.none() : Option.some([parent, parent] as const);
    });

const encodeContent = (content: unknown): Buffer => (Buffer.isBuffer(content) ? content : Buffer.from(Predicate.isString(content) ? content : Formatter.formatJson(content), 'utf-8'));

// --- [MODELS] --------------------------------------------------------------------------

class MemoryTree extends WritableConformanceTree {
    readonly #files = new Map<string, Buffer>();
    readonly #dirs = new Set<string>(['']);

    constructor(root: string, files: Record.ReadonlyRecord<string, unknown> = {}, directories: readonly string[] = []) {
        super(root, false);
        Record.toEntries(files).forEach(([file, content]) => {
            this.write(file, encodeContent(content));
        });
        directories.forEach((dir) => {
            this.addDirectory(dir);
        });
    }

    addDirectory(dirPath: string): void {
        const normalized = normalizeVirtual(dirPath);
        if (normalized !== '') {
            this.#dirs.add(normalized);
            ancestorsOf(normalized).forEach((parent) => {
                this.#dirs.add(parent);
            });
        }
    }

    override read(filePath: string): Buffer | null;
    override read(filePath: string, encoding: BufferEncoding): string | null;
    override read(filePath: string, encoding?: BufferEncoding): Buffer | string | null {
        return Option.fromUndefinedOr(this.#files.get(normalizeVirtual(filePath))).pipe(
            Option.map((buffer) => (encoding === undefined ? buffer : buffer.toString(encoding))),
            Option.getOrNull,
        );
    }

    override write(filePath: string, content: Buffer | string): void {
        Option.getOrThrowWith(
            Option.liftPredicate(this.isReadOnly, (readOnly) => !readOnly),
            () => new Error('tree.write is not available on a read-only MemoryTree'),
        );
        const normalized = normalizeVirtual(filePath);
        this.#files.set(normalized, Buffer.isBuffer(content) ? content : Buffer.from(content, 'utf-8'));
        ancestorsOf(normalized).forEach((parent) => {
            this.#dirs.add(parent);
        });
    }

    override exists(filePath: string): boolean {
        const normalized = normalizeVirtual(filePath);
        return normalized === '' || this.#files.has(normalized) || this.#dirs.has(normalized);
    }

    override isFile(filePath: string): boolean {
        return this.#files.has(normalizeVirtual(filePath));
    }

    override children(dirPath: string): string[] {
        const normalized = normalizeVirtual(dirPath);
        const prefix = normalized === '' ? '' : `${normalized}/`;
        return Array.dedupe(
            [...this.#files.keys(), ...this.#dirs.values()].flatMap((entry) => {
                const [first] = entry !== '' && entry !== normalized && entry.startsWith(prefix) ? entry.slice(prefix.length).split('/') : [];
                return first !== undefined && first.length > 0 ? [first] : [];
            }),
        ).toSorted(Order.String);
    }

    override delete(filePath: string): void {
        Option.getOrThrowWith(
            Option.liftPredicate(this.isReadOnly, (readOnly) => !readOnly),
            () => new Error('tree.delete is not available on a read-only MemoryTree'),
        );
        const normalized = normalizeVirtual(filePath);
        this.#files.delete(normalized);
        this.#dirs.delete(normalized);
        const prefix = `${normalized}/`;
        [...this.#files.keys()]
            .filter((key) => key.startsWith(prefix))
            .forEach((key) => {
                this.#files.delete(key);
            });
        [...this.#dirs.values()]
            .filter((key) => key.startsWith(prefix))
            .forEach((key) => {
                this.#dirs.delete(key);
            });
    }

    override rename(from: string, to: string): void {
        const content = this.#files.get(normalizeVirtual(from));
        if (content !== undefined) {
            this.delete(from);
            this.write(to, content);
        }
    }

    override listChanges() {
        return [];
    }
}

const buildGraphAndFileMap = ({ projects, files = {}, externalNodes = {} }: WorkspaceFixture): { readonly projectGraph: ProjectGraph; readonly fileMapCache: ConformanceRuleContext['fileMapCache']; readonly allFiles: Record.ReadonlyRecord<string, unknown> } => {
    const entries = Record.collect(projects, (name, { type = 'lib', root = `libs/${name}`, projectFiles = ['project.json'], depsItCreates = [], ...data }) => ({
        name,
        type,
        root: root === '.' ? '.' : normalizeVirtual(root),
        data: { root: root === '.' ? '.' : normalizeVirtual(root), ...data },
        projectFiles,
        depsItCreates,
    }));
    const nodes = Record.fromIterableWith(entries, ({ name, type, data }) => [name, { name, type, data } satisfies ProjectNode] as const);
    const dependencies = Record.fromIterableWith(entries, ({ name, depsItCreates }) => [name, depsItCreates.map((dep) => (Predicate.isString(dep) ? { source: name, target: dep, type: 'static' } : { source: name, target: dep[0], type: dep[1] }))] as const);
    const projectFileMap = Record.fromIterableWith(
        entries,
        ({ name, root, projectFiles, depsItCreates }) =>
            [
                name,
                projectFiles.map((file, index) => {
                    const full = root === '.' ? normalizeVirtual(file) : posix.join(root, normalizeVirtual(file));
                    const fileDeps =
                        index === 0
                            ? depsItCreates.flatMap((dep) =>
                                  Match.value(dep).pipe(
                                      Match.when(Predicate.isString, (target) => [target]),
                                      Match.when(([, kind]) => kind === 'implicit', Array.empty<string>),
                                      Match.orElse(([target]) => [target]),
                                  ),
                              )
                            : [];
                    return { file: full, hash: `hash:${full}`, ...(fileDeps.length > 0 && { deps: fileDeps }) };
                }),
            ] as const,
    );
    const ownedFiles = new Set(Record.values(projectFileMap).flat().map(Struct.get('file')));
    const generatedProjectFiles = Record.fromEntries(
        entries.flatMap(({ root, projectFiles }) =>
            projectFiles.flatMap((file) => {
                const full = root === '.' ? normalizeVirtual(file) : posix.join(root, normalizeVirtual(file));
                return full in files ? [] : [[full, full.endsWith('.json') ? '{}' : ''] as const];
            }),
        ),
    );
    const allFiles = { ...generatedProjectFiles, ...files };
    const nonProjectFiles = Record.keys(allFiles)
        .map(normalizeVirtual)
        .filter((file) => !ownedFiles.has(file))
        .map((file) => ({ file, hash: `hash:${file}` }));
    return {
        projectGraph: { nodes, dependencies, externalNodes: { ...externalNodes } },
        fileMapCache: { version: '6.0', nxVersion: '24.2.0', pathMappings: {}, nxJsonPlugins: [], fileMap: { projectFileMap, nonProjectFiles } },
        allFiles,
    };
};

const stripViolations = (result: Awaited<ReturnType<ConformanceRule<unknown>['implementation']>>) => {
    Option.getOrThrowWith(
        Option.liftPredicate(result.severity, (severity) => severity === 'high'),
        () => new Error(`Expected high severity, received ${result.severity}`),
    );
    return result.details.violations.map(({ sourceProject, file, workspaceViolation, message }) => ({
        ...(sourceProject !== undefined && { sourceProject }),
        ...(file !== undefined && { file }),
        ...(workspaceViolation !== undefined && { workspaceViolation }),
        message,
    }));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Conformance = {
    report:
        <Options>(rule: ConformanceRule<Options>, ruleOptions: Options) =>
        (fixture: WorkspaceFixture) => {
            const { projectGraph, fileMapCache, allFiles } = buildGraphAndFileMap(fixture);
            const tree = new MemoryTree(fixture.root ?? cwd(), allFiles, fixture.directories);
            return rule.implementation({ tree: convertToReadOnly(tree), projectGraph, fileMapCache, ruleOptions }).then(stripViolations);
        },
    fix:
        <Options>(rule: ConformanceRule<Options>, ruleOptions: Options) =>
        (fixture: WorkspaceFixture) =>
            Effect.gen(function* () {
                const { projectGraph, fileMapCache, allFiles } = buildGraphAndFileMap(fixture);
                const tree = new MemoryTree(fixture.root ?? cwd(), allFiles, fixture.directories);
                const result = yield* Effect.promise(() => rule.implementation({ tree: convertToReadOnly(tree), projectGraph, fileMapCache, ruleOptions }));
                const writable = new MemoryTree(fixture.root ?? cwd(), allFiles, fixture.directories);
                yield* UndefinedOr.match(rule.fixGenerator, {
                    onUndefined: () => Effect.void,
                    onDefined: (fixGenerator) =>
                        Effect.promise(() =>
                            Promise.resolve(
                                fixGenerator(writable, {
                                    violations: result.details.violations,
                                    ruleOptions,
                                    ...(result.details.fixGeneratorData !== undefined && { fixGeneratorData: result.details.fixGeneratorData }),
                                }),
                            ),
                        ),
                });
                const after = yield* Effect.promise(() => rule.implementation({ tree: convertToReadOnly(writable), projectGraph, fileMapCache, ruleOptions }));
                return {
                    before: stripViolations(result),
                    after: stripViolations(after),
                    read: (file: string) => writable.read(file, 'utf-8'),
                };
            }).pipe(Effect.runPromise),
    onDisk:
        <Options>(rule: ConformanceRule<Options>, ruleOptions: Options) =>
        (fixture: WorkspaceFixture) =>
            Effect.gen(function* () {
                const dir = yield* Effect.acquireDisposable(Effect.sync(() => mkdtempDisposableSync(join(tmpdir(), 'rasm-conformance-'))));
                const { projectGraph, fileMapCache, allFiles } = buildGraphAndFileMap(fixture);
                Record.toEntries(allFiles).forEach(([file, content]) => {
                    const target = join(dir.path, file);
                    mkdirSync(dirname(target), { recursive: true });
                    writeFileSync(target, encodeContent(content));
                });
                (fixture.directories ?? []).forEach((folder) => {
                    mkdirSync(join(dir.path, folder), { recursive: true });
                });
                fixture.setup?.(dir.path);
                const tree = new ReadOnlyConformanceTree(dir.path, false);
                return yield* Effect.promise(() => rule.implementation({ tree, projectGraph, fileMapCache, ruleOptions })).pipe(Effect.map(stripViolations));
            }).pipe(Effect.scoped, Effect.runPromise),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Conformance };
