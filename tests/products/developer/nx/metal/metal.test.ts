import { spawnSync } from 'node:child_process';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;
const LIBRARY = 'shaders/varying.metal';
const UNIT = 'shaders/main.metal';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.for([
    { case: 'with no NX_METAL_INPUTS, every unit', inputs: undefined, status: 1 },
    { case: 'the unit including a changed shader', inputs: Formatter.formatJson([LIBRARY]), status: 1 },
    { case: 'no unit for a changed Markdown file under the header globs', inputs: Formatter.formatJson(['shaders/notes.md']), status: 0 },
    { case: 'no unit where no file changed', inputs: '[]', status: 0 },
])('analyzes $case', ({ inputs, status }, { workspace }) => {
    workspace.write({
        '.config/metal.cfg': '-ffp-contract=off\n',
        [LIBRARY]: '#include <metal_stdlib>\ninline auto shade_value() -> metal::float2 { return metal::float2(1.0F); }\n',
        [UNIT]: '#include <metal_stdlib>\n#include "varying.metal"\n[[kernel]] void write_value(device float* output [[buffer(0)]], uint index [[thread_position_in_grid]]) { output[index] = shade_value(); }\n',
        'shaders/notes.md': '# varying\n',
    });

    const ran = spawnSync(...workspace.spawned(execPath, [fileURLToPath(new URL('metal.ts', import.meta.resolve('@rasm/nx-metal'))), '--config=.config/metal.cfg', '--header=shaders/**/*', '--', UNIT, LIBRARY], { encoding: 'utf-8', env: inputs === undefined ? {} : { NX_METAL_INPUTS: inputs } }));

    expect(ran.status).toBe(status);
    expect(ran.stderr.includes(`${UNIT}:3:`)).toBe(status === 1);
});
