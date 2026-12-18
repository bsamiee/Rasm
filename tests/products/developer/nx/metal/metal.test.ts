import { spawnSync } from 'node:child_process';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const METAL_CONFIG = fileURLToPath(new URL('../../../../../.config/metal.cfg', import.meta.url));
const METAL_RUNNER = fileURLToPath(new URL('metal.ts', import.meta.resolve('@rasm/nx-metal')));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-metal static analysis and AIR recursion checks', () => {
    it('re-checks a Metal translation unit when an included shader changes and excludes markdown edits', ({ workspace }) => {
        const library = 'shaders/varying.metal';
        const unit = 'shaders/main.metal';
        const args = [METAL_RUNNER, `--config=${METAL_CONFIG}`, '--header=shaders/**/*', '--', unit, library];
        const baseline = spawnSync(
            ...workspace
                .write({
                    [library]: '#include <metal_stdlib>\ninline auto shade_value() -> float { return 1.0F; }\n',
                    [unit]: '#include <metal_stdlib>\n#include "varying.metal"\n[[kernel]] void write_value(device float* output [[buffer(0)]], uint index [[thread_position_in_grid]]) { output[index] = shade_value(); }\n',
                })
                .spawned(execPath, args, { encoding: 'utf-8' }),
        );
        const incremental = spawnSync(...workspace.write({ [library]: '#include <metal_stdlib>\ninline auto shade_value() -> metal::float2 { return metal::float2(1.0F); }\n' }).spawned(execPath, args, { encoding: 'utf-8', env: { NX_METAL_INPUTS: Formatter.formatJson([library]) } }));

        expect([baseline.status, incremental.status]).toStrictEqual([0, 1]);
        expect(incremental.stderr).toContain(`${unit}:3:`);
    });
});
