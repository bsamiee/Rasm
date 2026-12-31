import { arch, platform } from 'node:process';
import { Match } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const host = `${Match.value(platform).pipe(
    Match.when('darwin', () => 'macos'),
    Match.when('win32', () => 'windows'),
    Match.orElse((system) => system),
)}-${arch}`;

const hostPlatform = { host, other: host === 'linux-x64' ? 'macos-arm64' : 'linux-x64' };

// --- [EXPORTS] -------------------------------------------------------------------------

export { hostPlatform };
