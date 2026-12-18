import { MetricReader } from '@opentelemetry/sdk-metrics';

// --- [MODELS] --------------------------------------------------------------------------

class Reader extends MetricReader {
    protected override onShutdown(): Promise<void> {
        return Promise.resolve();
    }

    protected override onForceFlush(): Promise<void> {
        return Promise.resolve();
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reader };
