import { layer } from '@effect/platform-cloudflare/CloudflareTracer';
import type { OtlpTelemetry } from '@rasm/telemetry/otlp';
import { Effect, Layer } from 'effect';
import { FetchHttpClient } from 'effect/http';

// --- [COMPOSITION] ---------------------------------------------------------------------

const cloudflareTelemetry = (options?: Omit<Parameters<typeof OtlpTelemetry.layerFromConfig>[0], 'runtimeMetrics'>) =>
    Layer.unwrap(Effect.promise(() => import('@rasm/telemetry/otlp')).pipe(Effect.map((otlp) => otlp.OtlpTelemetry.layerFromConfig({ ...options, runtimeMetrics: false })))).pipe(Layer.provideMerge(Layer.merge(layer, FetchHttpClient.layer)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { cloudflareTelemetry };
