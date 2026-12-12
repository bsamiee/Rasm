import { posix } from 'node:path';
import { Array, Option } from 'effect';
import { paths } from '#/workspace/paths';

// --- [OPERATIONS] ----------------------------------------------------------------------

const benchmarkPaths = (
    { root, name }: { readonly root: string; readonly name?: string | undefined },
    context?: { readonly options: { readonly baselinesPath?: string; readonly ledgerPath?: string }; readonly resolveOutput: (template: string, root: string, projectName?: string) => string },
): { readonly baselinesDir?: string; readonly ledgerPath?: string } => ({
    ...Array.findFirst(paths.ancestorsOrSelf(root), (at) => posix.basename(at) === 'benchmarks').pipe(
        Option.map((hub) => ({ baselinesDir: posix.join(hub, 'baselines'), ledgerPath: posix.join(hub, 'ledger/decision.tsv') })),
        Option.getOrUndefined,
    ),
    ...(context?.options.baselinesPath !== undefined && { baselinesDir: context.resolveOutput(context.options.baselinesPath, root, name) }),
    ...(context?.options.ledgerPath !== undefined && { ledgerPath: context.resolveOutput(context.options.ledgerPath, root, name) }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchmarkPaths };
