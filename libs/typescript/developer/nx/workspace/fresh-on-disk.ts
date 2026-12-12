import { env } from 'node:process';
import { isOnDaemon } from 'nx/src/daemon/is-on-daemon';

// --- [OPERATIONS] ----------------------------------------------------------------------

const freshOnDisk = (): boolean => env['NX_DAEMON_PROCESS'] === 'true' || isOnDaemon() || env['VITEST'] === 'true';

// --- [EXPORTS] -------------------------------------------------------------------------

export { freshOnDisk };
