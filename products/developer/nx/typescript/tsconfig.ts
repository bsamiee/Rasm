import { existsSync, globSync, realpathSync } from 'node:fs';
import { basename, dirname, extname, join, posix, relative, resolve } from 'node:path';
import { escapeGlob, normalizePath, type TargetConfiguration } from '@nx/devkit';
import { createTsModuleResolver, findProjectForPath, readFileIfExisting, readTsConfigWithoutFiles, tsEnums } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Match, Option, type Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { findImports } from 'nx/src/native';

// --- [VALUES] --------------------------------------------------------------------------

const JSON_MODULES = new Set<number | undefined>([tsEnums.ModuleKind.Node16, tsEnums.ModuleKind.Node18, tsEnums.ModuleKind.Node20, tsEnums.ModuleKind.NodeNext, tsEnums.ModuleKind.Preserve]);
const GLOB_MAGIC = /[*?\[\{]/v;
const DECLARATION = /\.d\.[cm]?ts$/v;
const UNMATCHED_FOLDERS = ['**/node_modules', '**/bower_components', '**/jspm_packages'];

// --- [TYPES] ---------------------------------------------------------------------------

const decodePaths = Schema.decodeUnknownSync(Schema.Struct(Struct.Record(['files', 'include', 'exclude'], Schema.String.pipe(Schema.Array, Schema.optionalKey))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const toExcludeGlob = (workspaceRoot: string, absolutePattern: string): Option.Option<string> =>
    Option.liftPredicate(NxWorkspace.relativize(workspaceRoot, absolutePattern), NxWorkspace.isWorkspacePath).pipe(Option.map((rel) => (!GLOB_MAGIC.test(rel) && posix.extname(posix.basename(rel)) === '' ? `${escapeGlob(rel)}/**` : rel)));
const isUnderAny = (target: string, folders: readonly string[]): boolean => folders.some((folder) => NxWorkspace.isContained(relative(folder, target)));

const Tsconfig = {
    file: 'tsconfig.json',
    createReader: (workspaceRoot: string, owners: Map<string, string>, namedInputs: Record.ReadonlyRecord<string, unknown>, cacheRoot: string) => {
        const disk = new Map<string, { readonly text: string; readonly path: string }>();
        const relativize = (abs: string) => NxWorkspace.relativize(workspaceRoot, abs);
        const manifestInput = 'manifest' in namedInputs ? 'manifest' : posix.join('{projectRoot}', NxWorkspace.MANIFESTS[0]);
        const resolveEntry = (file: string) =>
            Result.try({
                try: () => {
                    const chain = new Set<string>([file]);
                    const parsed = readTsConfigWithoutFiles(normalizePath(file), {
                        getCurrentDirectory: () => workspaceRoot,
                        readFile: (at) => {
                            const { text, path } = disk.getOrInsertComputed(resolve(workspaceRoot, at), (absolute) => ({ text: readFileIfExisting(absolute), path: existsSync(absolute) ? realpathSync(absolute) : absolute }));
                            chain.add(path);
                            return text;
                        },
                    });
                    const entryDir = dirname(file);
                    const { options } = parsed;
                    const incremental = options.incremental ?? options.composite ?? false;
                    const named = join(entryDir, basename(file, '.json'));
                    const state = incremental && options.noEmit === true && options.tsBuildInfoFile === undefined ? resolve(workspaceRoot, cacheRoot, 'tsc', `${relativize(named)}.tsbuildinfo`) : undefined;
                    const informed = incremental ? [relativize(state ?? options.tsBuildInfoFile ?? `${UndefinedOr.match(options.outDir, { onUndefined: () => named, onDefined: (out) => resolve(out, options.rootDir === undefined ? basename(named) : relative(options.rootDir, named)) })}.tsbuildinfo`)] : [];
                    const { files, include, exclude } = decodePaths(parsed.raw);
                    const paths = (values: readonly string[]) => values.map((at) => resolve(entryDir, at.replaceAll('${configDir}', entryDir)));
                    return {
                        file,
                        chain: [...chain],
                        files: paths(files ?? []),
                        include: paths(include ?? (files === undefined ? ['**/*'] : [])),
                        exclude: paths(exclude ?? []),
                        references: (parsed.projectReferences ?? []).map(({ path }) => resolve(extname(path) === '.json' ? path : join(path, Tsconfig.file))),
                        isSolution: files?.length === 0 && (include?.length ?? 0) === 0,
                        options,
                        state,
                        informed,
                    };
                },
                catch: (cause) => new Cause.UnknownError(cause, `${relativize(file)} does not parse as a tsconfig`),
            });
        const parsedConfigs = new Map<string, ReturnType<typeof resolveEntry>>();
        const resolved = (at: string) => parsedConfigs.getOrInsertComputed(at, resolveEntry);

        return (config: string) => {
            const owner = posix.dirname(config);
            const home = resolve(workspaceRoot, owner);
            const entry = resolve(workspaceRoot, config);
            const refsOf = (at: string): readonly string[] => (existsSync(at) ? Result.match(resolved(at), { onFailure: Array.empty, onSuccess: Struct.get('references') }) : []);

            return resolved(entry).pipe(
                Result.flatMap((rootCfg) => {
                    const localPaths = Reach.from([entry], (at) => refsOf(at).filter((ref) => findProjectForPath(relativize(ref), owners) === owner));
                    const localSet = new Set(localPaths);
                    const externalPaths = Reach.from(
                        localPaths.flatMap((at) => (at === entry && rootCfg.isSolution ? [] : refsOf(at))),
                        refsOf,
                    ).filter((at) => !localSet.has(at));
                    const [present, missing] = Array.partition(Array.dedupe([...localPaths, ...externalPaths]), (at) => (existsSync(at) ? Result.succeed(at) : Result.fail(at)));
                    return Result.all(present.map(resolved)).pipe(
                        Result.map((entries) => {
                            const byPath = new Map(entries.map((item) => [item.file, item] as const));
                            const local = localPaths.flatMap((at) => Array.fromNullishOr(byPath.get(at)));
                            const external = externalPaths.flatMap((at) => Array.fromNullishOr(byPath.get(at)));
                            const holding = local.filter((cfg) => !cfg.isSolution);
                            const checked = rootCfg.isSolution && holding.length + rootCfg.references.length === 0 ? [rootCfg] : [];
                            const externalDirs = Array.dedupe(external.map(({ file }) => dirname(file)));

                            const placed = holding.map(({ file, options, informed }) => {
                                const configDir = dirname(file);
                                const isComposite = options.composite === true;
                                const isNoEmit = options.noEmit === true;
                                const resolveJson = options.resolveJsonModule ?? JSON_MODULES.has(options.module);
                                const offset = options.outDir === undefined || options.rootDir === undefined ? '.' : relative(options.rootDir, configDir);
                                const emitBase = join(options.outDir ?? configDir, NxWorkspace.isContained(offset) ? offset : '.');
                                const distinctOut = options.outDir !== undefined && normalizePath(options.outDir) !== normalizePath(configDir);
                                const scripts = isNoEmit || options.emitDeclarationOnly === true ? [] : [join(emitBase, `**/*.{js,cjs,mjs,jsx}${options.sourceMap === true ? '{,.map}' : ''}`), ...(distinctOut && resolveJson ? [join(emitBase, '**/*.json')] : [])];
                                const declarations = isNoEmit || (options.declaration !== true && !isComposite) ? [] : [join(options.declarationDir ?? emitBase, `**/*.{d.ts,d.cts,d.mts}${options.declarationMap === true ? '{,.map}' : ''}`)];
                                const emitted = [...scripts, ...declarations].map(relativize);
                                const cleared = Array.isReadonlyArrayEmpty(emitted) || [emitBase, options.declarationDir ?? emitBase].some((at) => NxWorkspace.isContained(relative(at, configDir))) ? [] : emitted;
                                const excludeDir = (dir: string | undefined) => UndefinedOr.match(dir, { onUndefined: Array.empty<string>, onDefined: (at) => (normalizePath(at) === normalizePath(configDir) ? [] : Option.toArray(toExcludeGlob(workspaceRoot, at)).map((g) => `!{workspaceRoot}/${g}`)) });
                                return { emitted, informed, cleared: Array.isReadonlyArrayEmpty(cleared) ? [] : [...cleared, ...informed], outputExcludes: [...excludeDir(options.outDir), ...excludeDir(options.declarationDir), ...informed.map((at) => `!${NxWorkspace.fileset(at)}`)] };
                            });

                            const [workspaceConfigs, installedConfigs] = Array.partition(Array.dedupe(entries.flatMap(Struct.get('chain'))), (at) => Result.liftPredicate(relativize(at), NxWorkspace.isWorkspacePath, () => at));
                            const trackedFiles = holding.map(({ files, include, exclude, options }) => {
                                const extList = `ts,tsx,mts,cts${options.allowJs === true || options.checkJs === true ? ',js,jsx,mjs,cjs' : ''}${(options.resolveJsonModule ?? JSON_MODULES.has(options.module)) ? ',json' : ''}`;
                                const traced =
                                    Array.isReadonlyArrayNonEmpty(files) && Array.isReadonlyArrayEmpty(include)
                                        ? (() => {
                                              const resolveModule = createTsModuleResolver(options);
                                              return Reach.from(files.filter(existsSync), (current) =>
                                                  findImports({ tsconfig: [current] })
                                                      .flatMap(({ staticImportExpressions, dynamicImportExpressions }) => [...staticImportExpressions, ...dynamicImportExpressions])
                                                      .flatMap((spec) => Array.fromNullishOr(resolveModule(spec, current)))
                                                      .filter((at) => NxWorkspace.isWorkspacePath(relativize(at)) && !isUnderAny(at, externalDirs)),
                                              );
                                          })()
                                        : [];
                                const explicitPaths = Array.dedupe([...files, ...traced]).flatMap((at) => {
                                    const rel = relativize(at);
                                    return !NxWorkspace.isWorkspacePath(rel) || isUnderAny(at, externalDirs) ? [] : [rel];
                                });
                                const explicitInputs: NonNullable<TargetConfiguration['inputs']>[number][] = explicitPaths.map((rel) =>
                                    !NxWorkspace.isContained(posix.relative(owner, rel)) || rel.startsWith('.artifacts/') || rel.startsWith('.cache/') ? { fileset: NxWorkspace.fileset(rel), includeIgnored: true } : NxWorkspace.fileset(rel),
                                );
                                const includeGlobs = include.flatMap((pattern) =>
                                    Option.toArray(
                                        Option.liftPredicate(relativize(pattern), NxWorkspace.isWorkspacePath).pipe(
                                            Option.map((rel) => {
                                                const base = posix.basename(rel);
                                                return Match.value({ magic: GLOB_MAGIC.test(rel), ext: posix.extname(base), base, path: rel }).pipe(
                                                    Match.when({ magic: false, ext: '' }, () => (rel === '.' ? `**/*.{${extList}}` : `${escapeGlob(rel)}/**/*.{${extList}}`)),
                                                    Match.when(
                                                        ({ ext, path }) => ext === '' && (path.endsWith('/**/*') || path.endsWith('/**') || path === '**/*' || path === '**'),
                                                        () => `${rel.replace(/\/?\*\*\/?\*?$/v, (match) => (match.startsWith('/') ? '/**' : '**'))}/*.{${extList}}`,
                                                    ),
                                                    Match.when({ ext: '', base: '*' }, () => `${rel}.{${extList}}`),
                                                    Match.orElse(() => rel),
                                                );
                                            }),
                                        ),
                                    ),
                                );
                                const includeInputs: NonNullable<TargetConfiguration['inputs']>[number][] = includeGlobs.map((glob) => (DECLARATION.test(glob) ? { fileset: `{workspaceRoot}/${glob}`, includeIgnored: true } : `{workspaceRoot}/${glob}`));
                                const excludeGlobs = exclude.flatMap((pattern) => Option.toArray(toExcludeGlob(workspaceRoot, pattern)));
                                const declarationGlobs = includeGlobs.filter((glob) => DECLARATION.test(glob));
                                const walked = { cwd: workspaceRoot, exclude: [...UNMATCHED_FOLDERS, ...excludeGlobs] };
                                const linked = Array.difference(globSync(declarationGlobs, { ...walked, followSymlinks: true }), globSync(declarationGlobs, walked)).map((at): NonNullable<TargetConfiguration['inputs']>[number] => ({ fileset: NxWorkspace.fileset(normalizePath(at)), includeIgnored: true }));
                                return { inputs: [...explicitInputs, ...includeInputs, ...linked], explicitPaths, includeGlobs, excludeGlobs, tracedSources: traced.map(relativize).filter(NxWorkspace.isWorkspacePath) };
                            });
                            const safeExcludes = trackedFiles.flatMap((tracked, index) =>
                                tracked.excludeGlobs.flatMap((glob) =>
                                    trackedFiles.every(
                                        (other, otherIndex) =>
                                            otherIndex === index || other.excludeGlobs.includes(glob) || (other.explicitPaths.every((at) => !posix.matchesGlob(at, glob)) && other.includeGlobs.every((inc) => inc !== glob && !inc.startsWith('**') && !posix.matchesGlob(glob, inc) && !posix.matchesGlob(inc, glob))),
                                    )
                                        ? [`!{workspaceRoot}/${glob}`]
                                        : [],
                                ),
                            );
                            const ordered = Reach(
                                holding,
                                holding.flatMap((cfg) => cfg.references.flatMap((ref) => Array.fromNullishOr(byPath.get(ref)).map((upstream) => [upstream, cfg] as const))),
                            ).topo();
                            const commands = (checked.length > 0 ? checked : ordered).map(({ file, state }): Array.NonEmptyReadonlyArray<string> => {
                                const named = normalizePath(relative(home, file));
                                return ['tsc', ...(named === Tsconfig.file ? [] : ['-p', named]), ...(state === undefined ? [] : ['--tsBuildInfoFile', normalizePath(relative(home, state))])];
                            });
                            const reached = [...externalPaths.map(relativize), ...trackedFiles.flatMap(Struct.get('tracedSources'))].flatMap((at) => Array.fromNullishOr(findProjectForPath(at, owners)));
                            return {
                                reached: Array.difference(Array.dedupe(reached), [owner, '.']),
                                sources: Array.dedupe([...workspaceConfigs, ...missing.values().map(relativize).filter(NxWorkspace.isWorkspacePath), ...trackedFiles.flatMap(Struct.get('tracedSources')), posix.join(owner, NxWorkspace.MANIFESTS[0])]).map(escapeGlob),
                                commands,
                                outputs: Array.dedupe(placed.flatMap(Struct.get('emitted'))),
                                informed: Array.dedupe([...placed, ...checked].flatMap(Struct.get('informed'))),
                                cleared: Array.dedupe(placed.flatMap(Struct.get('cleared'))),
                                inputs: Plugin.joinInputs([
                                    'manifest' in namedInputs ? manifestInput : NxWorkspace.fileset(posix.join(owner, NxWorkspace.MANIFESTS[0])),
                                    ...workspaceConfigs.map((at) => NxWorkspace.fileset(at)),
                                    ...trackedFiles.flatMap(Struct.get('inputs')),
                                    ...safeExcludes,
                                    ...Array.dedupe(placed.flatMap(Struct.get('outputExcludes'))),
                                    `^${manifestInput}`,
                                    { dependentTasksOutputFiles: '**/*.{d.ts,d.cts,d.mts}', transitive: true },
                                ]),
                                installed: installedConfigs,
                            };
                        }),
                    );
                }),
            );
        };
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tsconfig };
