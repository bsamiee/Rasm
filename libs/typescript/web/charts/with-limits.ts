import type { InferableScaleLike } from '@tanstack/charts/types';
import { Function } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const withLimits = <Value extends number | Date>(scale: () => InferableScaleLike<Value>, limits: (extent: readonly [Value, Value]) => readonly [Value, Value] = Function.identity, { step }: { readonly step?: number } = {}) => Object.assign(() => scale(), { limits, ...(step !== undefined && { step }) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { withLimits };
