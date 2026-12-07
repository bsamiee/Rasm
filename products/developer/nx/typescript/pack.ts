import { join } from 'node:path';
import type { PackageManager } from '@nx/devkit';
import { type Array, Match } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const packCommand = (manager: PackageManager, destination: string | undefined): Array.NonEmptyReadonlyArray<string> =>
    Match.value(manager).pipe(
        Match.when('npm', () => ['npm', 'pack', ...(destination === undefined ? [] : ['--pack-destination', destination])] as const),
        Match.when('bun', () => ['bun', 'pm', 'pack', ...(destination === undefined ? [] : ['--destination', destination])] as const),
        Match.whenOr('pnpm', 'yarn', (tool) => [tool, 'pack', ...(destination === undefined ? [] : ['--out', join(destination, '%s.tgz')])] as const),
        Match.exhaustive,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { packCommand };
