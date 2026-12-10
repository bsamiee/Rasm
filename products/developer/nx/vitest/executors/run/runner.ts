import { writeFile } from 'node:fs';
import { createRequire } from 'node:module';
import { relative, resolve, sep } from 'node:path';
import process from 'node:process';
import { buffer } from 'node:stream/consumers';
import { format, promisify } from 'node:util';
import { deserialize, serialize } from 'node:v8';
import type { CliOptions, parseCLI, TestRunResult, TestsNotFoundError, Vitest } from 'vitest/node';

// --- [TYPES] ---------------------------------------------------------------------------

type RunnerOutcome =
    | {
          readonly ok: true;
          readonly results: readonly {
              readonly task: string;
              readonly result: {
                  readonly success: boolean;
                  readonly terminalOutput: string;
                  readonly startTime?: number;
                  readonly endTime?: number;
              };
          }[];
      }
    | { readonly ok: false; readonly error: string };

// --- [OPERATIONS] ----------------------------------------------------------------------

const errorReason = (cause: unknown): string => (Error.isError(cause) ? cause.message : format(cause));

const attempt = <A, B = Error>(fn: () => A | Promise<A>, onError: (error: unknown) => B): Promise<A | B> => Promise.try(fn).catch(onError);

const selectProjects = (projects: readonly string[], benchmark: boolean): readonly string[] => (benchmark ? projects.flatMap((name) => (name.length > 0 ? [name, `${name} (bench)`] : [])) : projects.filter((name) => name.length > 0));

const isRecord = (value: unknown): value is Record<string, unknown> => typeof value === 'object' && value !== null;

const isStringArray = (value: unknown): value is readonly string[] => globalThis.Array.isArray(value) && value.every((item) => typeof item === 'string');

const ownerOf = (root: string, homes: ReadonlyMap<string, string>, at: string): string | undefined => {
    const rel = relative(root, at).split(sep).join('/');
    const segments = rel === '' || rel === '.' ? [] : rel.split('/');
    const matched = segments.map((_, index) => segments.slice(0, segments.length - index).join('/')).find((candidate) => homes.has(candidate));
    return matched === undefined ? homes.get('.') : homes.get(matched);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const runGroup = (raw: unknown): Promise<RunnerOutcome> => {
    const invalidInput = Error.isError(raw) ? raw : new Error('Invalid Vitest batch input on stdin');
    const decoded =
        !Error.isError(raw) &&
        isRecord(raw) &&
        typeof raw['root'] === 'string' &&
        isStringArray(raw['words']) &&
        typeof raw['browser'] === 'boolean' &&
        (raw['maxWorkers'] === undefined || typeof raw['maxWorkers'] === 'number') &&
        globalThis.Array.isArray(raw['group']) &&
        raw['group'].length > 0 &&
        raw['group'].every(
            (
                task,
            ): task is {
                readonly id: string;
                readonly options: { readonly config: string; readonly projects: readonly string[]; readonly attachmentsDir?: string; readonly benchmark?: boolean };
                readonly project: { readonly data: { readonly root: string } };
            } => isRecord(task) && typeof task['id'] === 'string' && isRecord(task['options']) && typeof task['options']['config'] === 'string' && isStringArray(task['options']['projects']) && isRecord(task['project']) && isRecord(task['project']['data']) && typeof task['project']['data']['root'] === 'string',
        ) &&
        raw['group'][0] !== undefined
            ? {
                  root: raw['root'],
                  words: raw['words'],
                  browser: raw['browser'],
                  maxWorkers: raw['maxWorkers'],
                  group: raw['group'],
                  first: raw['group'][0],
              }
            : invalidInput;

    return Error.isError(decoded)
        ? Promise.resolve({ ok: false, error: decoded.stack ?? decoded.message })
        : attempt(
              () => {
                  const { config, attachmentsDir, benchmark = false } = decoded.first.options;
                  const entry = resolve(decoded.root, config);
                  const require: (specifier: 'vitest/node') => {
                      readonly createVitest: (options: CliOptions & { readonly benchmarkOnly?: boolean }) => Promise<Vitest>;
                      readonly parseCLI: typeof parseCLI;
                      readonly TestsNotFoundError: typeof TestsNotFoundError;
                  } = createRequire(entry);
                  const node = require('vitest/node');
                  const mode = benchmark ? 'bench' : 'run';
                  const { filter, options } = node.parseCLI(['vitest', mode, ...decoded.words]);
                  const singleTask = decoded.group.length === 1;
                  const homes = new Map(decoded.group.map(({ id, project }) => [singleTask ? '.' : project.data.root, id]));
                  return { ...decoded, config, attachmentsDir, benchmark, entry, node, mode, filter, options, singleTask, homes };
              },
              (error) => new Error(`${decoded.first.options.config} does not prepare Vitest: ${errorReason(error)}`),
          )
              .then((prepared): Promise<readonly [typeof prepared, Vitest | Error]> =>
                  Error.isError(prepared)
                      ? Promise.resolve([prepared, prepared] as const)
                      : Promise.all([
                            Promise.resolve(prepared),
                            attempt(
                                () =>
                                    prepared.node.createVitest({
                                        allowOnly: false,
                                        update: 'none',
                                        ...(prepared.maxWorkers !== undefined && { maxWorkers: prepared.maxWorkers }),
                                        ...prepared.options,
                                        config: prepared.entry,
                                        watch: false,
                                        ...(prepared.benchmark && { benchmarkOnly: true, coverage: { enabled: false } }),
                                        project: prepared.group.flatMap((task) => selectProjects(task.options.projects, prepared.benchmark)),
                                        ...(prepared.singleTask && prepared.attachmentsDir !== undefined && { attachmentsDir: resolve(prepared.root, prepared.attachmentsDir) }),
                                    }),
                                (error) => new Error(`${prepared.config} does not start Vitest: ${errorReason(error)}`),
                            ),
                        ] as const),
              )
              .then(([prepared, vitest]): Promise<readonly [typeof prepared, typeof vitest, ReadonlyMap<string, string | undefined>, TestRunResult | Error]> => {
                  const prior = [prepared, vitest].find((value): value is Error => Error.isError(value));
                  const ready = !Error.isError(prepared) && !Error.isError(vitest) ? { prepared, vitest } : undefined;
                  const byProjectName =
                      ready === undefined
                          ? new Map<string, string>()
                          : new Map(
                                ready.prepared.group.flatMap(({ id, options: { projects } }) =>
                                    selectProjects(projects, ready.prepared.benchmark)
                                        .filter((name) => name !== '')
                                        .map((name) => [name, id] as const),
                                ),
                            );
                  const owners =
                      ready === undefined
                          ? new Map<string, string | undefined>()
                          : new Map(
                                ready.vitest.projects.map((project) => {
                                    const suffix = ` (${project.config.browser.name})`;
                                    const bench: unknown = project.config.benchmark;
                                    const benchName = isRecord(bench) && typeof bench['projectName'] === 'string' ? bench['projectName'] : undefined;
                                    const benchOwner =
                                        ready.prepared.benchmark && benchName !== undefined
                                            ? [benchName, ...(project.config.browser.enabled && project.config.browser.name !== '' && benchName.endsWith(suffix) ? [benchName.slice(0, -suffix.length)] : [])].map((candidate) => byProjectName.get(candidate)).find((id) => id !== undefined)
                                            : undefined;
                                    const dir = 'dir' in project.config && typeof project.config.dir === 'string' && project.config.dir !== '' ? resolve(project.config.root, project.config.dir) : project.config.root;
                                    return [project.name, byProjectName.get(project.name) ?? benchOwner ?? ownerOf(ready.prepared.root, ready.prepared.homes, dir)] as const;
                                }),
                            );
                  ready?.vitest.projects.forEach((project) => {
                      const folder = ready.prepared.group.find(({ id }) => id === owners.get(project.name))?.options.attachmentsDir;
                      Object.assign(project.config, folder === undefined ? {} : { attachmentsDir: resolve(ready.prepared.root, folder) });
                  });
                  return ready === undefined
                      ? Promise.resolve([prepared, vitest, owners, prior ?? new Error('Vitest failed')] as const)
                      : Promise.all([
                            Promise.resolve(ready.prepared),
                            Promise.resolve(ready.vitest),
                            Promise.resolve(owners),
                            attempt(
                                () => ready.vitest.start(ready.prepared.filter),
                                (error): TestRunResult | Error => (error instanceof ready.prepared.node.TestsNotFoundError ? { testModules: [], unhandledErrors: [] } : new Error(`vitest ${ready.prepared.mode} over ${ready.prepared.config} stops before it reports: ${errorReason(error)}`)),
                            ),
                        ] as const);
              })
              .then(([prepared, vitest, owners, runResult]): Promise<readonly [typeof prepared, typeof vitest, typeof owners, typeof runResult, Error | void]> =>
                  !Error.isError(prepared) && !Error.isError(vitest)
                      ? Promise.all([
                            Promise.resolve(prepared),
                            Promise.resolve(vitest),
                            Promise.resolve(owners),
                            Promise.resolve(runResult),
                            attempt(
                                () => vitest.close(),
                                (error) => new Error(`vitest close over ${prepared.config} fails: ${errorReason(error)}`),
                            ),
                        ] as const)
                      : Promise.resolve([prepared, vitest, owners, runResult, undefined] as const),
              )
              .then(([prepared, vitest, owners, runResult, closeResult]): RunnerOutcome => {
                  const failure = [prepared, vitest, runResult, closeResult].find((value): value is Error => Error.isError(value));
                  const errorMessage = failure === undefined ? 'Vitest failed' : (failure.stack ?? failure.message);
                  const active = !Error.isError(prepared) && !Error.isError(vitest) && !Error.isError(runResult) && failure === undefined ? { prepared, vitest, runResult } : undefined;
                  const moduleErrorGroups =
                      active === undefined
                          ? []
                          : active.runResult.testModules.flatMap((mod) => [
                                { by: owners.get(mod.project.name), projectName: mod.project.name, title: mod.relativeModuleId, errors: mod.errors() },
                                ...mod.children.allSuites().map((suite) => ({ by: owners.get(mod.project.name), projectName: mod.project.name, title: `${mod.relativeModuleId} > ${suite.fullName}`, errors: suite.errors() })),
                                ...mod.children.allTests('failed').map((testCase) => ({ by: owners.get(mod.project.name), projectName: mod.project.name, title: `${mod.relativeModuleId} > ${testCase.fullName}`, errors: testCase.result().errors ?? [] })),
                            ]);
                  const reports =
                      active === undefined
                          ? []
                          : [
                                ...moduleErrorGroups.flatMap(({ by, projectName, title, errors }) => errors.map(({ stack, message }) => ({ by, said: `FAIL ${projectName} ${title}\n${stack ?? message}` }))),
                                ...(active.vitest.config.dangerouslyIgnoreUnhandledErrors ? [] : active.runResult.unhandledErrors).map((error) => ({
                                    by: isRecord(error) && typeof error['VITEST_TEST_PATH'] === 'string' ? ownerOf(active.prepared.root, active.prepared.homes, error['VITEST_TEST_PATH']) : null,
                                    said: `unhandled error: ${format(error)}`,
                                })),
                            ];
                  const exited = active !== undefined && reports.length === 0 && process.exitCode !== undefined && process.exitCode !== 0 ? [{ by: null, said: `vitest ${active.prepared.mode} over ${active.prepared.config} sets exit code ${process.exitCode} with no test failing, as a run-level check failed` }] : [];
                  const kind = active?.prepared.benchmark === true ? 'benchmark' : 'test';
                  const results =
                      active === undefined
                          ? []
                          : active.prepared.group.map(({ id }) => {
                                const own = active.runResult.testModules.filter((mod) => owners.get(mod.project.name) === id);
                                const lines = [...(own.length > 0 || active.vitest.config.passWithNoTests ? [] : [`no ${kind} module of ${id} ran`]), ...[...reports, ...exited].filter(({ by }) => (by ?? id) === id).map((row) => row.said)];
                                const tests = own.flatMap((mod) => mod.children.allTests().toArray());
                                const times = tests.flatMap((testCase) => {
                                    const diag = testCase.diagnostic();
                                    return diag === undefined ? [] : [diag.startTime, diag.startTime + diag.duration];
                                });
                                return {
                                    task: id,
                                    result: {
                                        success: lines.length === 0 && own.every((mod) => mod.ok()),
                                        terminalOutput: lines.join('\n'),
                                        ...(times.length > 0 && {
                                            startTime: Math.round(times.reduce((a, b) => Math.min(a, b))),
                                            endTime: Math.round(times.reduce((a, b) => Math.max(a, b))),
                                        }),
                                    },
                                };
                            });
                  return active === undefined ? { ok: false, error: errorMessage } : { ok: true, results };
              })
              .catch((error: unknown): RunnerOutcome => ({ ok: false, error: Error.isError(error) ? (error.stack ?? error.message) : format(error) }));
};

(import.meta.main
    ? (): void => {
          attempt(
              () => buffer(process.stdin),
              (error) => new Error(`Failed to read Vitest batch input on stdin: ${errorReason(error)}`),
          )
              .then((bytes) =>
                  Error.isError(bytes)
                      ? bytes
                      : attempt(
                            (): unknown => deserialize(bytes),
                            (error) => new Error(`Failed to decode Vitest batch input on stdin: ${errorReason(error)}`),
                        ),
              )
              .then(runGroup)
              .then((outcome) => promisify(writeFile)(3, serialize(outcome)))
              .catch((error: unknown) => {
                  process.stderr.write(`${errorReason(error)}\n`);
              });
      }
    : () => undefined)();

// --- [EXPORTS] -------------------------------------------------------------------------

export { runGroup };
