import type { ChartPoint, SceneNode } from '@tanstack/charts/types';
import { Array } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ownersOf = (node: SceneNode): readonly ChartPoint[] => {
    const interaction = 'interaction' in node ? node.interaction : undefined;
    return interaction?.points ?? node.pointOwners ?? Array.fromNullishOr(interaction?.point ?? node.pointOwner);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ownersOf };
