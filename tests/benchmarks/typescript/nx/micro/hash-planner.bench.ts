import { Micro } from '@rasm/testing/nx/micro';
import { MicroGraph } from '@rasm/testing/nx/micro-graph';
import { Array, Order, Record } from 'effect';
import { HashPlanner } from 'nx/src/native';
import { transformProjectGraphForRust } from 'nx/src/native/transform-objects';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { expect, it } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const regime = (count: number) => {
    const graph = MicroGraph.make(count);
    const projects = Record.keys(graph.nodes);
    const taskIds = projects.flatMap((project) => MicroGraph.targets.map((target) => `${project}:${target}`)).toSorted(Order.String);
    return {
        name: `hash-planner:${count}-projects`,
        operation: () => {
            const taskGraph = createTaskGraph(graph, {}, projects, [...MicroGraph.targets], undefined, {});
            return new HashPlanner(MicroGraph.nxJson, transformProjectGraphForRust(graph)).getPlans(Record.keys(taskGraph.tasks), taskGraph);
        },
        verify: (plans: ReturnType<HashPlanner['getPlans']>) => {
            const entries = Record.toEntries(plans).toSorted(Order.mapInput(Order.String, ([task]) => task));
            expect(entries.map(([task]) => task)).toStrictEqual(taskIds);
            expect(entries.every(([, instructions]) => Array.isReadonlyArrayNonEmpty(instructions))).toBe(true);
            expect(plans[`${MicroGraph.name(count - 1)}:build`]?.length).toBeGreaterThan(plans[`${MicroGraph.name(0)}:build`]?.length ?? 0);
            return Micro.digest(entries);
        },
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it('creates a task graph and computes native hash plans over layered project DAGs', (context) => Micro.run(context, [regime(12), regime(480)]));
