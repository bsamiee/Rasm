import type { NxJsonConfiguration, ProjectGraph } from '@nx/devkit';
import type { Mode } from '#/mode';

// --- [TYPES] ---------------------------------------------------------------------------

interface Context {
    readonly workspaceRoot: string;
    readonly graph: ProjectGraph;
    readonly nxJson: NxJsonConfiguration;
    readonly mode: typeof Mode.Type;
    readonly compareUnbatched: boolean;
    readonly profileDir?: string;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export type { Context };
