import type { ProjectGraph } from '@nx/devkit';
import { Micro } from '@rasm/testing/nx/micro';
import { MicroGraph } from '@rasm/testing/nx/micro-graph';
import { Array, Order, Record } from 'effect';
import { createTaskPlanningContext } from 'nx/src/hasher/task-planning-context';
import { hydrateExplanation } from 'nx/src/project-graph/affected/affected-reasons';
import { selectAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { WholeFileChange } from 'nx/src/project-graph/file-utils';
import { expect, it } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const evaluate = async (graph: ProjectGraph, context: ReturnType<typeof createTaskPlanningContext>, changedFile: string) => {
    const selected = await selectAffectedTasks(
        graph,
        MicroGraph.nxJson,
        context,
        { targets: [...MicroGraph.targets], changedFiles: [changedFile], overrides: {}, extraTargetDependencies: {}, excludeTaskDependencies: false, exclude: [], explain: true },
        { touchedFiles: [{ file: changedFile, getChanges: () => [new WholeFileChange()] }] },
    );
    return {
        selected: [...selected.affectedTaskIds].toSorted(Order.String),
        explanation: selected.explanation === undefined ? undefined : hydrateExplanation(selected.explanation),
    };
};

const regime = (count: number, change: 'leaf' | 'root') => {
    const index = change === 'leaf' ? count - 1 : 0;
    const graph = MicroGraph.make(count);
    const planning = createTaskPlanningContext(graph, MicroGraph.nxJson);
    const changedFile = `${MicroGraph.root(index)}/entry.ts`;
    const affectedProjects = change === 'leaf' ? [MicroGraph.name(index)] : Array.makeBy(count, MicroGraph.name);
    const expectedTasks = affectedProjects.flatMap((project) => MicroGraph.targets.map((target) => `${project}:${target}`)).toSorted(Order.String);
    return {
        name: `affected-selection:${change}-${count}-projects`,
        operation: () => evaluate(graph, planning, changedFile),
        verify: ({ selected, explanation }: Awaited<ReturnType<typeof evaluate>>) => {
            expect(selected).toStrictEqual(expectedTasks);
            expect(Record.keys(explanation?.affected ?? {}).toSorted(Order.String)).toStrictEqual(expectedTasks);
            expect(explanation?.touched).toContain(`${MicroGraph.name(index)}:build`);
            expect(explanation?.touched.every((task) => expectedTasks.includes(task))).toBe(true);
            return Micro.digest({ selected, touched: explanation?.touched.toSorted(Order.String) });
        },
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it('selects affected tasks for a leaf change versus a root shared-library cascade', (context) => Micro.run(context, [regime(12, 'leaf'), regime(480, 'root')]));
