import { createRequire } from 'node:module';
import { dirname, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import type { ExecutorContext, TaskGraph, TaskGraphExecutor } from '@nx/devkit';

// --- [SERVICES] ------------------------------------------------------------------------

const BATCH_IMPLS = new Map<string, TaskGraphExecutor<Record<string, unknown>>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRecord = (value: unknown): value is Record<string, unknown> => typeof value === 'object' && value !== null && !Array.isArray(value);

// --- [COMPOSITION] ---------------------------------------------------------------------

const handle = (request: unknown): Promise<{ readonly results: readonly { readonly task: string; readonly result: unknown }[] }> => {
    const inputs = isRecord(request) && isRecord(request['inputs']) ? [request['inputs']].find((map): map is Record<string, Record<string, unknown>> => Reflect.ownKeys(map).every((key) => typeof key === 'string' && isRecord(map[key]))) : undefined;
    const valid = [request].find(
        (
            value,
        ): value is {
            readonly taskGraph: TaskGraph;
            readonly context: ExecutorContext;
        } => isRecord(value) && isRecord(value['taskGraph']) && isRecord(value['taskGraph']['tasks']) && Array.isArray(value['taskGraph']['roots']) && isRecord(value['context']) && typeof value['context']['root'] === 'string' && isRecord(value['context']['projectsConfigurations']),
    );
    return valid === undefined || inputs === undefined
        ? Promise.reject(new Error('Invalid oxlint batch request'))
        : (() => {
              const { taskGraph, context } = valid;
              const cached = BATCH_IMPLS.get(context.root);
              const batchPromise =
                  cached === undefined
                      ? Promise.try(() => createRequire(join(context.root, 'package.json')).resolve('@nx/oxlint/executors.json'))
                            .catch(() => createRequire(import.meta.url).resolve('@nx/oxlint/executors.json'))
                            .then((manifest) => {
                                const loadJson: (id: string) => unknown = createRequire(import.meta.url);
                                const parsed = loadJson(manifest);
                                const batchImpl = isRecord(parsed) && isRecord(parsed['executors']) && isRecord(parsed['executors']['lint']) && typeof parsed['executors']['lint']['batchImplementation'] === 'string' ? parsed['executors']['lint']['batchImplementation'] : undefined;
                                return batchImpl === undefined ? Promise.reject(new Error(`${manifest} declares no executors.lint.batchImplementation`)) : resolve(dirname(manifest), batchImpl.endsWith('.js') ? batchImpl : `${batchImpl}.js`);
                            })
                            .then((resolved) =>
                                import(pathToFileURL(resolved).href).then((loaded: { readonly default?: TaskGraphExecutor<Record<string, unknown>> }) =>
                                    loaded.default === undefined
                                        ? Promise.reject(new Error(`${resolved} exports no default batchImplementation`))
                                        : (() => {
                                              BATCH_IMPLS.set(context.root, loaded.default);
                                              return loaded.default;
                                          })(),
                                ),
                            )
                      : Promise.resolve(cached);
              return batchPromise
                  .then((batch) => batch(taskGraph, inputs, {}, context))
                  .then((produced) => (Symbol.asyncIterator in produced ? Array.fromAsync(produced) : Reflect.ownKeys(produced).flatMap((task) => (typeof task === 'string' ? [{ task, result: produced[task] }] : []))))
                  .then((results) => ({ results }));
          })();
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
