import { ReadOnlyConformanceTree } from '@nx/conformance';
import { resolveRule } from '@nx/conformance/resolve-rule';
import { conformanceRulesRunner } from '@nx/conformance/rules-runner';
import { output } from '@nx/devkit';
import { readFileMapCache, readNxJsonFromDisk } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Array, Effect, Predicate, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const checkConformance = executor(Schema.Struct({}).annotate({ description: 'Runs configured Nx conformance rules against the workspace project graph' }), function* (_, { isVerbose, nxJsonConfiguration, projectGraph, root }) {
    const conformance = yield* Effect.fromNullishOr(nxJsonConfiguration.conformance ?? readNxJsonFromDisk().conformance).pipe(Effect.mapError(() => NxError.of({ _tag: 'Missing', expected: 'nx.json conformance configuration' }, 'conformance')));
    const fileMapCache = yield* Effect.fromNullishOr(readFileMapCache()).pipe(Effect.mapError(() => NxError.of({ _tag: 'Unavailable' }, 'fileMapCache')));
    const loadedRules = yield* Effect.forEach(
        conformance.rules,
        Effect.fnUntraced(function* ({ rule, options, projects, status }) {
            yield* NxError.of({ _tag: 'Unsupported', expected: 'local conformance rule', actual: rule }, rule).pipe(Effect.when(Effect.succeed(rule.startsWith('nx-cloud:'))));
            const resolved = yield* Effect.tryPromise({
                try: () => resolveRule({ rule, ...(options !== undefined && { options }), ...(projects !== undefined && { projects }), ...(status !== undefined && { status }) }),
                catch: NxError.from({ _tag: 'Unavailable' }, rule),
            });
            return yield* Effect.fromNullishOr(resolved.error === null ? resolved.data : null).pipe(Effect.mapError(() => NxError.of({ _tag: 'Missing', expected: 'resolvable conformance rule' }, rule, resolved.error)));
        }),
        { concurrency: 'unbounded' },
    );
    const { ruleResults } = yield* Effect.tryPromise({
        try: () => conformanceRulesRunner({ tree: new ReadOnlyConformanceTree(root, isVerbose), projectGraph, fileMapCache, loadedRules, applyFixGenerators: false }),
        catch: NxError.from({ _tag: 'Refused', detail: 'conformance rules runner failed' }, 'conformance'),
    });
    const failing = ruleResults.filter(({ details }) => Array.isReadonlyArrayNonEmpty(details.violations));
    yield* Effect.forEach(failing, (result) => {
        const bodyLines = result.details.violations.map(({ file, sourceProject, message }) => [sourceProject, file, message].filter(Predicate.isNotUndefined).join(': '));
        const title = `${result.ruleData.name} (${result.severity}, ${result.resolvedStatus})`;
        return Effect.sync(() => (result.resolvedStatus === 'enforced' ? output.error({ title, bodyLines }) : output.warn({ title, bodyLines })));
    });
    yield* Effect.when(
        Effect.sync(() => output.success({ title: 'Conformance checks passed', bodyLines: [`Checked ${loadedRules.length} conformance rule(s) with no violations.`] })),
        Effect.succeed(failing.length === 0),
    );
    yield* NxError.of({ _tag: 'Refused', detail: 'conformance check failed' }, 'conformance').pipe(Effect.when(Effect.succeed(failing.some(({ resolvedStatus }) => resolvedStatus === 'enforced'))));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { checkConformance };
