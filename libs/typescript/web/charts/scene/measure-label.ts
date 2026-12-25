import type { ChartBounds, ChartLayoutOptions, SceneLabel } from '@tanstack/charts/types';

// --- [OPERATIONS] ----------------------------------------------------------------------

const measureLabel = ({ measureText, typography }: ChartLayoutOptions, { x, y, text, fontSize = 0, fontWeight = 400, anchor = 'start', baseline = 'auto' }: Omit<SceneLabel, 'kind' | 'key'>): ChartBounds => {
    const ink = measureText?.(text, { fontFamily: '', fontStyle: 'normal', fontStretch: 'normal', letterSpacing: 0, fontScale: 1, direction: 'inherit', ...typography, fontSize, fontWeight, anchor, baseline }) ?? { x: 0, y: 0, width: 0, height: 0 };
    return { x: x + ink.x, y: y + ink.y, width: ink.width, height: ink.height };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { measureLabel };
