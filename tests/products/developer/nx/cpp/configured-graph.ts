import type { ProjectGraph } from '@nx/devkit';
import cpp from '@rasm/nx-cpp';
import { cmake } from '@rasm/nx-cpp/executors/cmake';
import type { Workspace } from '@rasm/testing/workspace';
import { Record } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const configuredGraph = (workspace: Workspace, options?: Parameters<NonNullable<typeof cpp.createNodes>[1]>[1], configureTarget = 'configure') =>
    workspace
        .graph(cpp, options)
        .then((graph: ProjectGraph) => Promise.all(Record.keys(Record.filter(graph.nodes, ({ data }) => data.targets?.[configureTarget] !== undefined)).map((project) => workspace.execute(cmake, { graph, project, target: configureTarget }))))
        .then(() => workspace.graph(cpp, options));

// --- [EXPORTS] -------------------------------------------------------------------------

export { configuredGraph };
