import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { MicroGraph } from '@rasm/testing/nx/micro-graph';
import { Array, Equivalence, Order, Record } from 'effect';
import { HashPlanner } from 'nx/src/native';
import { transformProjectGraphForRust } from 'nx/src/native/transform-objects';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { type Bench, it } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const regime = (bench: Bench, count: number) => {
    const graph = MicroGraph.make(count);
    const projects = Record.keys(graph.nodes);
    const taskIds = projects.flatMap((project) => MicroGraph.targets.map((target) => `${project}:${target}`)).toSorted(Order.String);
    return BenchmarkCase.sync(bench, `hash-planner:${count}-projects`, {
        work: () => {
            const taskGraph = createTaskGraph(graph, {}, projects, [...MicroGraph.targets], undefined, {});
            return new HashPlanner(MicroGraph.nxJson, transformProjectGraphForRust(graph)).getPlans(Record.keys(taskGraph.tasks), taskGraph);
        },
        validate: (plans) => Equivalence.Array(Equivalence.String)(Record.keys(plans).toSorted(Order.String), taskIds) && Record.values(plans).every(Array.isReadonlyArrayNonEmpty) && (plans[`${MicroGraph.name(count - 1)}:build`]?.length ?? 0) > (plans[`${MicroGraph.name(0)}:build`]?.length ?? 0),
        fingerprint: (plans) => Record.toEntries(plans).toSorted(Order.mapInput(Order.String, ([task]) => task)),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it('creates a task graph and computes native hash plans over layered project DAGs', async ({ bench }) => {
    const registrations = [regime(bench, 12), regime(bench, 480)];
    Oracle.scale(await bench.compare(...registrations), registrations);
});
