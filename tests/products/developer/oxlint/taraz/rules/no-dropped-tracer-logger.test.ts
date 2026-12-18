import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-dropped-tracer-logger', {
    valid: [
        {
            name: 'allows Logger.layer without a merged tracer layer or alongside NodeSdk.layer',
            code: `import { Layer, Logger } from 'effect'; import { NodeSdk, OtelTracer } from '@effect/opentelemetry'; Logger.layer([Logger.consoleJson]); const telemetry = OtelTracer.layerGlobal; const consoleOnly = Logger.layer([Logger.consoleJson]); run(telemetry, consoleOnly); Layer.merge(NodeSdk.layer(() => ({ logRecordProcessor })), Logger.layer([Logger.consoleJson]));`,
        },
        {
            name: 'allows Logger.layer that keeps tracerLogger, sets mergeWithExisting true, or spreads dynamic loggers',
            code: `import { Layer, Logger } from 'effect'; import { OtelTracer } from '@effect/opentelemetry'; Layer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson, Logger.tracerLogger])); Layer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson], { mergeWithExisting: true })); Layer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson, ...loggerPlugins]));`,
        },
        { name: 'allows Layer.mergeAll when a later Logger.layer restores Logger.tracerLogger', code: `import { Layer, Logger } from 'effect'; import { OtelTracer } from '@effect/opentelemetry'; Layer.mergeAll(OtelTracer.layerGlobal, Logger.layer([]), Logger.layer([Logger.tracerLogger]));` },
    ],
    invalid: [
        {
            name: 'suggests adding mergeWithExisting true when Layer.merge pairs OtelTracer with a console-only logger list',
            code: `import { Layer, Logger } from 'effect';\nimport { OtelTracer } from '@effect/opentelemetry';\nLayer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson]));`,
            errors: [{ messageId: 'dropped', line: 3, suggestions: [{ messageId: 'dropped', output: `import { Layer, Logger } from 'effect';\nimport { OtelTracer } from '@effect/opentelemetry';\nLayer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson], { mergeWithExisting: true }));` }] }],
        },
        {
            name: 'suggests adding mergeWithExisting true when an empty Logger.layer is piped into Layer.merge with OtlpTracer',
            code: `import { Layer, Logger } from 'effect';\nimport { OtlpTracer } from 'effect/observability';\nconst tracer = OtlpTracer.layer(options);\nLogger.layer([]).pipe(Layer.merge(tracer));`,
            errors: [{ messageId: 'dropped', line: 4, suggestions: [{ messageId: 'dropped', output: `import { Layer, Logger } from 'effect';\nimport { OtlpTracer } from 'effect/observability';\nconst tracer = OtlpTracer.layer(options);\nLogger.layer([], { mergeWithExisting: true }).pipe(Layer.merge(tracer));` }] }],
        },
        {
            name: 'reports explicit mergeWithExisting false without emitting a suggestion',
            code: `import { Layer, Logger } from 'effect';\nimport { OtelTracer } from '@effect/opentelemetry';\nLayer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson], { mergeWithExisting: false }));`,
            errors: [{ messageId: 'dropped', line: 3, suggestions: null }],
        },
    ],
});
