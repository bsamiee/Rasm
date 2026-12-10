import type { NxJsonConfiguration, ProjectGraph } from '@nx/devkit';
import { Array, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const targets = ['build', 'check', 'test'] as const;
const nxJson: NxJsonConfiguration = {
    namedInputs: {
        default: ['{projectRoot}/**/*', '!{projectRoot}/README.md'],
        production: ['default', '!{projectRoot}/**/*.{spec,test,bench}.ts'],
    },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const name = (index: number) => `pkg-${String(index).padStart(4, '0')}`;
const root = (index: number) => `libs/domain-${index % 10}/${name(index)}`;
const make = (count: number): ProjectGraph => {
    const indices = Array.makeBy(count, (index) => index);
    return {
        nodes: Record.fromEntries(
            indices.map((index) => [
                name(index),
                {
                    name: name(index),
                    type: 'lib' as const,
                    data: {
                        root: root(index),
                        targets: {
                            build: { executor: 'nx:noop', cache: true, inputs: ['production', '^production'], dependsOn: ['^build'], outputs: [`{workspaceRoot}/.artifacts/${name(index)}`] },
                            check: { executor: 'nx:noop', cache: true, inputs: ['default', '^production'] },
                            test: { executor: 'nx:noop', cache: true, inputs: ['default', '^production'], dependsOn: ['build'] },
                        },
                    },
                },
            ]),
        ),
        dependencies: Record.fromEntries(indices.map((index) => [name(index), index === 0 ? [] : [{ source: name(index), target: name(Math.floor((index - 1) / 2)), type: 'static' as const }]])),
        externalNodes: {},
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

const MicroGraph = { make, name, root, targets, nxJson };

export { MicroGraph };
