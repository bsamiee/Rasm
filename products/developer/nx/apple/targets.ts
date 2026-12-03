import { join } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { PLATFORM } from '@rasm/nx/inference';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INPUTS: NonNullable<TargetConfiguration['inputs']> = [{ runtime: 'swift -print-target-info | plutil -extract compilerVersion raw - && xcrun --show-sdk-build-version' }, PLATFORM];

// --- [OPERATIONS] ----------------------------------------------------------------------

const workspacePath = (at: string) => join('{workspaceRoot}', escapeGlob(at));

// --- [EXPORTS] -------------------------------------------------------------------------

export { INPUTS, workspacePath };
