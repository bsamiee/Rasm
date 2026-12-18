import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-dropped-tracer-logger', {
    valid: [
        { name: 'accepts a logger list alone', code: `import { Logger } from 'effect'; Logger.layer([Logger.consoleJson]);` },
        { name: 'accepts a logger list and a tracer that are never merged', code: `import { Logger } from 'effect'; import { OtelTracer } from '@effect/opentelemetry'; const telemetry = OtelTracer.layerGlobal; const consoleOnly = Logger.layer([Logger.consoleJson]); run(telemetry, consoleOnly);` },
        { name: 'accepts a logger list beside an SDK layer', code: `import { Layer, Logger } from 'effect'; import { NodeSdk } from '@effect/opentelemetry'; Layer.merge(NodeSdk.layer(() => ({ logRecordProcessor })), Logger.layer([Logger.consoleJson]));` },
        { name: 'accepts a list that keeps the tracer logger', code: `import { Layer, Logger } from 'effect'; import { OtelTracer } from '@effect/opentelemetry'; Layer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson, Logger.tracerLogger]));` },
        { name: 'accepts a list merged with the existing loggers', code: `import { Layer, Logger } from 'effect'; import { OtelTracer } from '@effect/opentelemetry'; Layer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson], { mergeWithExisting: true }));` },
        { name: 'accepts a list that spreads other loggers', code: `import { Layer, Logger } from 'effect'; import { OtelTracer } from '@effect/opentelemetry'; Layer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson, ...loggerPlugins]));` },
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
        {
            name: 'suggests merging a logger list provided to a tracer layer',
            code: `import { Layer, Logger } from 'effect';\nimport { OtelTracer } from '@effect/opentelemetry';\nLayer.provideMerge(Logger.layer([Logger.consoleJson]), OtelTracer.layerGlobal);`,
            errors: [{ messageId: 'dropped', line: 3, suggestions: [{ messageId: 'dropped', output: `import { Layer, Logger } from 'effect';\nimport { OtelTracer } from '@effect/opentelemetry';\nLayer.provideMerge(Logger.layer([Logger.consoleJson], { mergeWithExisting: true }), OtelTracer.layerGlobal);` }] }],
        },
    ],
});

testRule('no-field-in-log-message', {
    valid: [
        { name: 'accepts a success value', code: `import { Effect } from 'effect'; Effect.matchEffect({ onSuccess: e => Effect.logInfo(e), onFailure: fail });` },
        { name: 'accepts a cause', code: `import { Effect } from 'effect'; Effect.tapCause((cause) => Effect.logWarning('failed', cause));` },
        { name: 'accepts a failure wrapped in a cause', code: `import { Cause, Effect } from 'effect'; Effect.catch((error) => Effect.logError('failed', Cause.fail(error)));` },
        { name: 'accepts a failure passed to another function', code: `import { Effect } from 'effect'; Effect.tapError((e) => other(e, Effect.logInfo(message)));` },
        { name: 'accepts a name held outside the callback', code: `import { Effect } from 'effect'; Effect.logInfo('started', cause);` },
        { name: 'accepts a logger as the initial value of Array.reduce', code: `import { Array, Console } from 'effect'; Array.reduce(xs, Console.log, f);` },
        { name: 'accepts a logger as the initial value of a curried Array.reduce', code: `import { Array, Console } from 'effect'; Array.reduce(Console.log, f);` },
        { name: 'accepts a logger as the initial value of a native reduce', code: `import { Console } from 'effect'; [1].reduce(f, Console.log);` },
        { name: 'accepts a logger as the receiver of a native callback', code: `[1].findIndex(f, console.log);` },
        { name: 'accepts a logger in Effect.flatMap', code: `import { Console, Effect } from 'effect'; Effect.flatMap(task, Console.log);` },
        { name: 'accepts a logger in Option.map', code: `import { Effect, Option } from 'effect'; Option.map(value, Effect.logInfo);` },
        { name: 'accepts a logger in forEach of an unknown value', code: `import { Console } from 'effect'; topic.forEach(Console.log);` },
        { name: 'allows shadowed Console passed to Effect.forEach', code: `import { Effect } from 'effect'; function run(Console) { return Effect.forEach(xs, Console.log); }` },
    ],
    invalid: [
        {
            name: 'suggests wrapping Console.log in a unary callback for Effect.findFirst',
            code: `import { Console, Effect } from 'effect';\nEffect.findFirst(xs, Console.log);`,
            errors: [{ messageId: 'index', line: 2, suggestions: [{ messageId: 'index', output: `import { Console, Effect } from 'effect';\nEffect.findFirst(xs, (item) => Console.log(item));` }] }],
        },
        {
            name: 'reports logger passed as reducer callback to Array.reduce, piped reduceRight, and native reduce',
            code: `import { Array, Console, pipe } from 'effect';\nArray.reduce(xs, seed, Console.log);\npipe(xs, Array.reduceRight(seed, Console.warn));\n[1].reduce(console.info, 0);`,
            errors: [
                { messageId: 'reduce', line: 2 },
                { messageId: 'reduce', line: 3 },
                { messageId: 'reduce', line: 4 },
            ],
        },
        {
            name: 'suggests wrapping raw failure parameter in Cause.fail inside Effect.matchEffect onFailure',
            code: `import { Effect } from 'effect';\nEffect.matchEffect({ onFailure: (e) => Effect.logError(e), onSuccess: done });`,
            errors: [{ messageId: 'failure', line: 2, suggestions: [{ messageId: 'failure', output: `import { Cause, Effect } from 'effect';\nEffect.matchEffect({ onFailure: (e) => Effect.logError(Cause.fail(e)), onSuccess: done });` }] }],
        },
        { name: 'reports structured object literal passed directly as a log message argument', code: `import { Effect } from 'effect';\nEffect.logInfo('started', { port });`, errors: [{ messageId: 'field', line: 2 }] },
        { name: 'suggests a unary callback for a curried Array.takeWhile', code: `import { Array } from 'effect';\nArray.takeWhile(console.log);`, errors: [{ messageId: 'index', line: 2, suggestions: [{ messageId: 'index', output: `import { Array } from 'effect';\nArray.takeWhile((item) => console.log(item));` }] }] },
        { name: 'suggests a unary callback for Array.every', code: `import { Array } from 'effect';\nArray.every(xs, console.log);`, errors: [{ messageId: 'index', line: 2, suggestions: [{ messageId: 'index', output: `import { Array } from 'effect';\nArray.every(xs, (item) => console.log(item));` }] }] },
        { name: 'suggests a unary callback for a native forEach', code: `[1, 2].forEach(console.log);`, errors: [{ messageId: 'index', line: 1, suggestions: [{ messageId: 'index', output: `[1, 2].forEach((item) => console.log(item));` }] }] },
        { name: 'suggests a unary callback for a native findLastIndex', code: `[1, 2].findLastIndex(console.warn);`, errors: [{ messageId: 'index', line: 1, suggestions: [{ messageId: 'index', output: `[1, 2].findLastIndex((item) => console.warn(item));` }] }] },
        {
            name: 'suggests a unary callback for Effect.forEach with options',
            code: `import { Console, Effect } from 'effect';\nEffect.forEach(lines, Console.log, { discard: true });`,
            errors: [{ messageId: 'index', line: 2, suggestions: [{ messageId: 'index', output: `import { Console, Effect } from 'effect';\nEffect.forEach(lines, (item) => Console.log(item), { discard: true });` }] }],
        },
        {
            name: 'suggests a unary callback for a piped Effect.forEach',
            code: `import { Effect as Fx, pipe } from 'effect';\npipe(lines, Fx.forEach(Fx.logInfo, opts));`,
            errors: [{ messageId: 'index', line: 2, suggestions: [{ messageId: 'index', output: `import { Effect as Fx, pipe } from 'effect';\npipe(lines, Fx.forEach((item) => Fx.logInfo(item), opts));` }] }],
        },
        {
            name: 'suggests a unary callback for a logger held under another name',
            code: `import { Array, Console } from 'effect';\nconst emit = Console.warn; Array.map(rows, emit);`,
            errors: [{ messageId: 'index', line: 2, suggestions: [{ messageId: 'index', output: `import { Array, Console } from 'effect';\nconst emit = Console.warn; Array.map(rows, (item) => emit(item));` }] }],
        },
        {
            name: 'suggests a cause for the failure Effect.tapError receives',
            code: `import { Effect } from 'effect';\nEffect.tapError((failure) => Effect.logWarning('load failed', failure));`,
            errors: [{ messageId: 'failure', line: 2, suggestions: [{ messageId: 'failure', output: `import { Cause, Effect } from 'effect';\nEffect.tapError((failure) => Effect.logWarning('load failed', Cause.fail(failure)));` }] }],
        },
        {
            name: 'suggests a cause for the failure Effect.tapErrorTag receives',
            code: `import { Effect } from 'effect';\nEffect.tapErrorTag('Failed', (e) => Effect.logError(e));`,
            errors: [{ messageId: 'failure', line: 2, suggestions: [{ messageId: 'failure', output: `import { Cause, Effect } from 'effect';\nEffect.tapErrorTag('Failed', (e) => Effect.logError(Cause.fail(e)));` }] }],
        },
        {
            name: 'suggests a cause for the failure Effect.catchTags receives',
            code: `import { Effect } from 'effect';\nEffect.catchTags({ Failed: (e) => Effect.logWarning('load', e) });`,
            errors: [{ messageId: 'failure', line: 2, suggestions: [{ messageId: 'failure', output: `import { Cause, Effect } from 'effect';\nEffect.catchTags({ Failed: (e) => Effect.logWarning('load', Cause.fail(e)) });` }] }],
        },
    ],
});
