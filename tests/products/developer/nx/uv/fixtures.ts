import { execFileSync } from 'node:child_process';
import { mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { it as workspaced } from '@rasm/testing/nx';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const version = execFileSync('uv', ['self', 'version', '--short', '--color', 'never'], { encoding: 'utf-8' }).trim();
const BUILT = `\n[build-system]\nrequires = ["uv_build==${version}"]\nbuild-backend = "uv_build"\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = workspaced.extend('temporary', { auto: true }, ({ workspace }, { onCleanup }) => {
    const folder = join(workspace.root, 'tmp', 'temporary');
    mkdirSync(folder, { recursive: true });
    vi.stubEnv('TMPDIR', folder);
    onCleanup(() => {
        vi.unstubAllEnvs();
    });
    return folder;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { BUILT, it };
