import { join } from 'node:path';
import type { detectPackageManager } from '@nx/devkit';
import { type Array, Match } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const packCommand = (manager: ReturnType<typeof detectPackageManager>, destination: string | undefined): Array.NonEmptyReadonlyArray<string> =>
    Match.value(manager).pipe(
        Match.when('pnpm', () => ['pnpm', 'pack', ...(destination === undefined ? [] : ['--out', join(destination, '%s.tgz')])] as const),
        Match.when('npm', () => ['npm', 'pack', ...(destination === undefined ? [] : ['--pack-destination', destination])] as const),
        Match.when('yarn', () => ['yarn', 'pack', ...(destination === undefined ? [] : ['--out', join(destination, '%s.tgz')])] as const),
        Match.when('bun', () => ['bun', 'pm', 'pack', ...(destination === undefined ? [] : ['--destination', destination])] as const),
        Match.exhaustive,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { packCommand };
