import { assert, describe, it } from '@effect/vitest';
import { Role } from '@rasm/pdf/interchange/role';
import { Option } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe('structure roles', () => {
    it.each([
        { role: 'H1', level: 1 },
        { role: 'H12', level: 12 },
        { role: 'H', level: null },
        { role: 'P', level: null },
    ] as const)('reads $level as the heading level of $role', ({ role, level }) => {
        assert.strictEqual(Option.getOrNull(Role.level(role)), level);
    });
});
