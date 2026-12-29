import type { ChartPositionScaleOptions, ChartValue, InferableScaleLike } from '@tanstack/charts/types';
import { Predicate } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Scale extends InferableScaleLike<ChartValue> {
    readonly copy: () => Scale;
    readonly range: InferableScaleLike<ChartValue>['range'] & (() => readonly number[]);
    readonly nice?: (count?: number) => unknown;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isScaleFactory = (source: unknown): source is () => Scale => Predicate.isFunction(source) && !('copy' in source);

const configured = (source: ChartPositionScaleOptions['scale']): source is Scale => Predicate.isFunction(source) && 'copy' in source;

const mapScale = Object.assign(
    (source: ChartPositionScaleOptions['scale'], transform: (scale: Scale, inferred: boolean) => Scale): ChartPositionScaleOptions['scale'] => {
        const inferred = isScaleFactory(source);
        const apply = (scale: Scale): Scale => {
            const { copy } = scale;
            return Object.assign(transform(scale, inferred), { copy: () => apply(copy()) });
        };
        const instance = configured(source) ? apply(source.copy()) : source;
        return inferred ? () => apply(source()) : instance;
    },
    { isScaleFactory },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { mapScale, type Scale };
