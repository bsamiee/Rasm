import { existsSync, globSync, statSync } from 'node:fs';
import { createRequire } from 'node:module';
import { basename, dirname, extname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import { escapeGlob, normalizePath, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, isRelativePath } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Match, Option, type Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { findImports } from 'nx/src/native';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TSCONFIG = 'tsconfig.json';
const JSON_MODULES = new Set(['nodenext', 'node16', 'node18', 'node20', 'preserve']);
const GLOB_MAGIC = /[*?\[\{]/v;
const DECLARATION = /\.d\.[cm]?ts$/v;
const UNMATCHED_FOLDERS = ['**/node_modules', '**/bower_components', '**/jspm_packages'];
const TS_EXTENSIONS = ['.ts', '.tsx', '.mts', '.cts', '.d.ts', '.d.mts', '.d.cts', '.js', '.jsx', '.mjs', '.cjs', '.json'] as const;
const ESM_REWRITES: readonly (readonly [RegExp, readonly string[]])[] = [
    [/\.js$/v, ['.ts', '.tsx', '.d.ts', '.js']],
    [/\.jsx$/v, ['.tsx', '.jsx']],
    [/\.mjs$/v, ['.mts', '.d.mts', '.mjs']],
    [/\.cjs$/v, ['.cts', '.d.cts', '.cjs']],
];

// --- [MODELS] --------------------------------------------------------------------------

const CompilerOptions = Schema.Struct({
    ...Struct.Record(['composite', 'incremental', 'noEmit', 'emitDeclarationOnly', 'declaration', 'declarationMap', 'sourceMap', 'allowJs', 'checkJs', 'resolveJsonModule'], Schema.optionalKey(Schema.Boolean)),
    ...Struct.Record(['module', 'outDir', 'rootDir', 'declarationDir', 'tsBuildInfoFile'], Schema.optionalKey(Schema.String)),
});
const RawTsconfig = Schema.Struct({
    extends: Schema.Union([Schema.String, Schema.Array(Schema.String)]).pipe(Schema.optionalKey),
    ...Struct.Record(['files', 'include', 'exclude'], Schema.String.pipe(Schema.Array, Schema.optionalKey)),
    references: Schema.Struct({ path: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
    compilerOptions: Schema.optionalKey(CompilerOptions),
});
const decodeRaw = Schema.decodeUnknownResult(RawTsconfig);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isFile = (at: string): boolean => statSync(at, { throwIfNoEntry: false })?.isFile() === true;
const expandPath = (pattern: string, declaredIn: string, entryDir: string): string => {
    const replaced = pattern.replaceAll('${configDir}', entryDir);
    return isAbsolute(replaced) ? replaced : resolve(declaredIn, replaced);
};
const toExcludeGlob = (workspaceRoot: string, absolutePattern: string): Option.Option<string> =>
    Option.liftPredicate(NxWorkspace.relativize(workspaceRoot, absolutePattern), NxWorkspace.isWorkspacePath).pipe(Option.map((rel) => (!GLOB_MAGIC.test(rel) && posix.extname(posix.basename(rel)) === '' ? `${escapeGlob(rel)}/**` : rel)));
const isUnderAny = (target: string, folders: readonly string[]): boolean => folders.some((folder) => NxWorkspace.isContained(relative(folder, target)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Tsconfig = {
    createReader: (workspaceRoot: string, owners: Map<string, string>, namedInputs: Record.ReadonlyRecord<string, unknown>) => {
        const rawCache = new Map<string, Result.Result<typeof RawTsconfig.Type, Cause.UnknownError>>();
        const relativize = (abs: string) => NxWorkspace.relativize(workspaceRoot, abs);
        const upstreamManifest = 'manifest' in namedInputs ? '^manifest' : '^{projectRoot}/package.json';

        const resolveEntry = (entry: string) => {
            const seen = new Set<string>();
            const visit = (file: string): Result.Result<readonly (readonly [string, typeof RawTsconfig.Type])[], Cause.UnknownError> => {
                const fresh = !seen.has(file);
                seen.add(file);
                return fresh
                    ? rawCache
                          .getOrInsertComputed(file, (at) => {
                              const failed = (cause: unknown) => new Cause.UnknownError(cause, `${relativize(at)} does not parse as a tsconfig`);
                              return Result.try({ try: (): unknown => readJsonFile(at), catch: failed }).pipe(Result.flatMap((parsed) => decodeRaw(parsed).pipe(Result.mapError(failed))));
                          })
                          .pipe(
                              Result.flatMap((raw) =>
                                  Result.all(
                                      Array.ensure(raw.extends ?? [])
                                          .toReversed()
                                          .flatMap((spec) => {
                                              const base = resolve(dirname(file), spec);
                                              const load = createRequire(file);
                                              const found = isRelativePath(spec) || isAbsolute(spec) ? Array.findFirst([base, `${base}.json`, join(base, TSCONFIG)], isFile) : Array.findFirst([spec, `${spec}.json`, `${spec}/${TSCONFIG}`], (candidate) => Option.liftThrowable(load.resolve)(candidate));
                                              return found.pipe(Option.map(visit), Option.toArray);
                                          }),
                                  ).pipe(Result.map((rest) => [[file, raw] as const, ...rest.flat()])),
                              ),
                          )
                    : Result.succeed([]);
            };
            return visit(entry).pipe(
                Result.map((chain) => {
                    const entryDir = dirname(entry);
                    const merged: typeof CompilerOptions.Type = Array.reduce(chain.toReversed(), {}, (acc: typeof CompilerOptions.Type, [, raw]) => ({ ...acc, ...raw.compilerOptions }));
                    const pathOption = (key: 'outDir' | 'rootDir' | 'declarationDir' | 'tsBuildInfoFile') =>
                        Array.findFirst(chain, ([, raw]) => raw.compilerOptions?.[key] !== undefined).pipe(
                            Option.flatMap(([file, raw]) => Option.map(Option.fromUndefinedOr(raw.compilerOptions?.[key]), (val) => expandPath(val, dirname(file), entryDir))),
                            Option.getOrUndefined,
                        );
                    const pickPaths = (key: 'files' | 'include' | 'exclude') => Array.findFirst(chain, ([, raw]) => raw[key] !== undefined).pipe(Option.map(([file, raw]) => (raw[key] ?? []).map((item) => expandPath(item, dirname(file), entryDir))));
                    const files = pickPaths('files');
                    const include = Option.getOrElse(pickPaths('include'), () => (Option.isSome(files) ? [] : [join(entryDir, '**/*')]));
                    return {
                        file: entry,
                        chain: chain.map(([file]) => file),
                        extendsSpecifiers: chain.flatMap(([, raw]) => Array.ensure(raw.extends ?? []).filter((spec) => !isRelativePath(spec) && !isAbsolute(spec))),
                        files: Option.getOrElse(files, Array.empty<string>),
                        include,
                        exclude: Option.getOrElse(pickPaths('exclude'), Array.empty<string>),
                        references: (chain[0]?.[1].references ?? []).map(({ path }) => resolve(entryDir, extname(path) === '.json' ? path : join(path, TSCONFIG))),
                        isSolution: Option.exists(files, Array.isReadonlyArrayEmpty) && Array.isReadonlyArrayEmpty(include),
                        options: { ...merged, outDir: pathOption('outDir'), rootDir: pathOption('rootDir'), declarationDir: pathOption('declarationDir'), tsBuildInfoFile: pathOption('tsBuildInfoFile') },
                    };
                }),
            );
        };

        return (config: string) => {
            const owner = posix.dirname(config);
            const home = resolve(workspaceRoot, owner);
            const entry = resolve(workspaceRoot, config);
            const entryCache = new Map<string, ReturnType<typeof resolveEntry>>();
            const resolved = (at: string) => entryCache.getOrInsertComputed(at, resolveEntry);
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

                            const placed = holding.map(({ file, options }) => {
                                const configDir = dirname(file);
                                const isComposite = options.composite === true;
                                const isNoEmit = options.noEmit === true;
                                const resolveJson = options.resolveJsonModule === true || JSON_MODULES.has((options.module ?? '').toLowerCase());
                                const offset = options.outDir === undefined || options.rootDir === undefined ? '.' : relative(options.rootDir, configDir);
                                const emitBase = join(options.outDir ?? configDir, NxWorkspace.isContained(offset) ? offset : '.');
                                const distinctOut = options.outDir !== undefined && normalizePath(options.outDir) !== normalizePath(configDir);
                                const scripts = isNoEmit || options.emitDeclarationOnly === true ? [] : [join(emitBase, `**/*.{js,cjs,mjs,jsx}${options.sourceMap === true ? '{,.map}' : ''}`), ...(distinctOut && resolveJson ? [join(emitBase, '**/*.json')] : [])];
                                const declarations = isNoEmit || (options.declaration !== true && !isComposite) ? [] : [join(options.declarationDir ?? emitBase, `**/*.{d.ts,d.cts,d.mts}${options.declarationMap === true ? '{,.map}' : ''}`)];
                                const emitted = [...scripts, ...declarations].map(relativize);
                                const named = join(configDir, basename(file, '.json'));
                                const informed =
                                    options.incremental === true || isComposite
                                        ? [relativize(options.tsBuildInfoFile ?? `${UndefinedOr.match(options.outDir, { onUndefined: () => named, onDefined: (out) => (options.rootDir === undefined ? join(out, basename(named)) : resolve(out, relative(options.rootDir, named))) })}.tsbuildinfo`)]
                                        : [];
                                const cleared = Array.isReadonlyArrayEmpty(emitted) || [emitBase, options.declarationDir ?? emitBase].some((at) => NxWorkspace.isContained(relative(at, configDir))) ? [] : emitted;
                                const excludeDir = (dir: string | undefined) => UndefinedOr.match(dir, { onUndefined: Array.empty<string>, onDefined: (at) => (normalizePath(at) === normalizePath(configDir) ? [] : Option.toArray(toExcludeGlob(workspaceRoot, at)).map((g) => `!{workspaceRoot}/${g}`)) });
                                return { emitted, informed, cleared, outputExcludes: [...excludeDir(options.outDir), ...excludeDir(options.declarationDir), ...informed.map((at) => `!${NxWorkspace.fileset(at)}`)] };
                            });

                            const [workspaceConfigs, installedConfigs] = Array.partition(Array.dedupe(entries.flatMap(Struct.get('chain'))), (at) => Result.liftPredicate(relativize(at), NxWorkspace.isWorkspacePath, () => at));
                            const trackedFiles = holding.map(({ files, include, exclude, options }) => {
                                const extList = `ts,tsx,mts,cts${options.allowJs === true || options.checkJs === true ? ',js,jsx,mjs,cjs' : ''}${options.resolveJsonModule === true || JSON_MODULES.has((options.module ?? '').toLowerCase()) ? ',json' : ''}`;
                                const traced =
                                    Array.isReadonlyArrayNonEmpty(files) && Array.isReadonlyArrayEmpty(include)
                                        ? Reach.from(files.filter(existsSync), (current) =>
                                              findImports({ tsconfig: [current] })
                                                  .flatMap(({ staticImportExpressions, dynamicImportExpressions }) => [...staticImportExpressions, ...dynamicImportExpressions])
                                                  .filter(isRelativePath)
                                                  .flatMap((spec) => {
                                                      const base = resolve(dirname(current), spec);
                                                      const rewritten = Array.findFirst(ESM_REWRITES, ([pattern]) => pattern.test(base)).pipe(
                                                          Option.map(([pattern, exts]) => exts.map((ext) => base.replace(pattern, ext))),
                                                          Option.getOrElse(Array.empty<string>),
                                                      );
                                                      return Option.toArray(Array.findFirst([...rewritten, base, ...TS_EXTENSIONS.map((ext) => `${base}${ext}`), ...TS_EXTENSIONS.map((ext) => join(base, `index${ext}`))], isFile));
                                                  })
                                                  .filter((at) => NxWorkspace.isWorkspacePath(relativize(at)) && !isUnderAny(at, externalDirs)),
                                          )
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
                            const specifiers = Array.dedupe(local.flatMap(Struct.get('extendsSpecifiers')));
                            const installedFromExtends = specifiers.length > 0 ? Plugin.imports({ workspaceRoot, file: config, specifiers }).installed : [];
                            const ordered = Reach(
                                holding,
                                holding.flatMap((cfg) => cfg.references.flatMap((ref) => Array.fromNullishOr(byPath.get(ref)).map((upstream) => [upstream, cfg] as const))),
                            ).topo();
                            const commands = (checked.length > 0 ? checked : ordered).map(({ file }): Array.NonEmptyReadonlyArray<string> => {
                                const named = normalizePath(relative(home, file));
                                return named === TSCONFIG ? ['tsc'] : ['tsc', '-p', named];
                            });
                            return {
                                sources: Array.dedupe([...workspaceConfigs, ...missing.values().map(relativize).filter(NxWorkspace.isWorkspacePath), ...trackedFiles.flatMap(Struct.get('tracedSources')), posix.join(owner, 'package.json')]).map(escapeGlob),
                                commands,
                                outputs: Array.dedupe(placed.flatMap(Struct.get('emitted'))),
                                informed: Array.dedupe(placed.flatMap(Struct.get('informed'))),
                                cleared: Array.dedupe(placed.flatMap(Struct.get('cleared'))),
                                inputs: Plugin.joinInputs([
                                    'manifest' in namedInputs ? 'manifest' : NxWorkspace.fileset(posix.join(owner, 'package.json')),
                                    ...workspaceConfigs.map((at) => NxWorkspace.fileset(at)),
                                    ...trackedFiles.flatMap(Struct.get('inputs')),
                                    ...safeExcludes,
                                    ...Array.dedupe(placed.flatMap(Struct.get('outputExcludes'))),
                                    upstreamManifest,
                                    { dependentTasksOutputFiles: '**/*.{d.ts,d.cts,d.mts}', transitive: true },
                                ]),
                                installed: Array.dedupe([...installedConfigs, ...installedFromExtends]),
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
