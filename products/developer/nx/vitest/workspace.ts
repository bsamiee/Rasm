import type { CreateNodes } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { EXTENSIONS, SUITE } from '#/config';
import { createNodes as projectNodes } from '#/plugin';

// --- [COMPOSITION] ---------------------------------------------------------------------

const createNodes: CreateNodes = [
    `{package.json,**/vite.config.${EXTENSIONS}}`,
    (files, options, context) => {
        const root = files.includes('package.json') ? globWithWorkspaceContext(context.workspaceRoot, [SUITE.pattern]) : Promise.resolve([]);
        return root.then((configs) => projectNodes[1]([...files.filter((file) => file !== 'package.json'), ...configs], options, context));
    },
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
