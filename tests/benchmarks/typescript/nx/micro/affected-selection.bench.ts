import type { ProjectGraph } from '@nx/devkit';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { MicroGraph } from '@rasm/testing/nx/micro-graph';
import { Array, Equivalence, Order, Record } from 'effect';
import { createTaskPlanningContext } from 'nx/src/hasher/task-planning-context';
import { hydrateExplanation } from 'nx/src/project-graph/affected/affected-reasons';
import { selectAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { WholeFileChange } from 'nx/src/project-graph/file-utils';
import { type Bench, it } from 'vitest';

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

const sameNames = Equivalence.Array(Equivalence.String);

const regime = (bench: Bench, count: number, change: 'leaf' | 'root') => {
    const index = change === 'leaf' ? count - 1 : 0;
    const graph = MicroGraph.make(count);
    const planning = createTaskPlanningContext(graph, MicroGraph.nxJson);
    const changedFile = `${MicroGraph.root(index)}/entry.ts`;
    const affectedProjects = change === 'leaf' ? [MicroGraph.name(index)] : Array.makeBy(count, MicroGraph.name);
    const expectedTasks = affectedProjects.flatMap((project) => MicroGraph.targets.map((target) => `${project}:${target}`)).toSorted(Order.String);
    return BenchmarkCase.async(bench, `affected-selection:${change}-${count}-projects`, {
        work: () => evaluate(graph, planning, changedFile),
        validate: ({ selected, explanation }) =>
            explanation !== undefined && sameNames(selected, expectedTasks) && sameNames(Record.keys(explanation.affected).toSorted(Order.String), expectedTasks) && explanation.touched.includes(`${MicroGraph.name(index)}:build`) && explanation.touched.every((task) => expectedTasks.includes(task)),
        fingerprint: ({ selected, explanation }) => ({ selected, touched: explanation?.touched.toSorted(Order.String) }),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it('selects affected tasks for a leaf change versus a root shared-library cascade', async ({ bench }) => {
    const registrations = [regime(bench, 12, 'leaf'), regime(bench, 480, 'root')];
    Oracle.scale(await bench.compare(...registrations), registrations);
});
