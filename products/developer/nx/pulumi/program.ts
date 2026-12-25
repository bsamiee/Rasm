import type { NxRuntime } from '@rasm/nx/runtime';
import type { Effect, Record } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type PulumiProgram = (run: {
    readonly scope: 'local' | 'cloud';
    readonly hosted: readonly string[];
    readonly app?: { readonly config: string; readonly outputs: readonly string[] };
}) => Effect.Effect<{ readonly name: string; readonly organization?: string | undefined; readonly env: Record.ReadonlyRecord<string, string>; readonly resources: Effect.Effect<Record.ReadonlyRecord<string, unknown>, Error, NxRuntime['Services']> }, Error, NxRuntime['Services']>;

// --- [EXPORTS] -------------------------------------------------------------------------

export type { PulumiProgram };
