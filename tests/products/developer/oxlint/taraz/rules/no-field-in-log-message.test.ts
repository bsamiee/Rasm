import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-field-in-log-message', {
    valid: [
        {
            name: 'allows logging success values, Cause values, and Cause.fail-wrapped errors',
            code: `import { Cause, Effect } from 'effect'; Effect.matchEffect({ onSuccess: (e) => Effect.logInfo(e), onFailure: fail }); Effect.tapCause((cause) => Effect.logWarning('failed', cause)); Effect.catch((error) => Effect.logError('failed', Cause.fail(error))); Effect.tapError((e) => other(e, Effect.logInfo(message))); Effect.logInfo('started', cause);`,
        },
        {
            name: 'allows Console.log passed as initial accumulator, thisArg, or unary callback',
            code: `import { Array, Console, Effect, Option } from 'effect'; Array.reduce(xs, Console.log, f); [1].reduce(f, Console.log); [1].findIndex(f, console.log); Effect.flatMap(task, Console.log); Option.map(value, Effect.logInfo); topic.forEach(Console.log);`,
        },
        { name: 'allows shadowed Console passed to Effect.forEach', code: `import { Effect } from 'effect'; function run(Console) { return Effect.forEach(xs, Console.log); }` },
    ],
    invalid: [
        {
            name: 'suggests wrapping Console.log in a unary callback for Effect.findFirst',
            code: `import { Console, Effect } from 'effect';\nEffect.findFirst(xs, Console.log);`,
            errors: [{ messageId: 'index', line: 2, suggestions: [{ messageId: 'index', output: `import { Console, Effect } from 'effect';\nEffect.findFirst(xs, (item) => Console.log(item));` }] }],
        },
        {
            name: 'suggests wrapping console.log in a unary callback for Array.takeWhile and native forEach',
            code: `import { Array } from 'effect';\nArray.takeWhile(console.log);\n[1, 2].forEach(console.log);`,
            errors: [
                { messageId: 'index', line: 2, suggestions: [{ messageId: 'index', output: `import { Array } from 'effect';\nArray.takeWhile((item) => console.log(item));\n[1, 2].forEach(console.log);` }] },
                { messageId: 'index', line: 3, suggestions: [{ messageId: 'index', output: `import { Array } from 'effect';\nArray.takeWhile(console.log);\n[1, 2].forEach((item) => console.log(item));` }] },
            ],
        },
        {
            name: 'suggests wrapping piped Effect.logInfo and aliased Console.warn in unary callbacks',
            code: `import { Array, Console, Effect as Fx, pipe } from 'effect';\npipe(lines, Fx.forEach(Fx.logInfo, opts));\nconst emit = Console.warn; Array.map(rows, emit);`,
            errors: [
                { messageId: 'index', line: 2, suggestions: [{ messageId: 'index', output: `import { Array, Console, Effect as Fx, pipe } from 'effect';\npipe(lines, Fx.forEach((item) => Fx.logInfo(item), opts));\nconst emit = Console.warn; Array.map(rows, emit);` }] },
                { messageId: 'index', line: 3, suggestions: [{ messageId: 'index', output: `import { Array, Console, Effect as Fx, pipe } from 'effect';\npipe(lines, Fx.forEach(Fx.logInfo, opts));\nconst emit = Console.warn; Array.map(rows, (item) => emit(item));` }] },
            ],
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
            name: 'suggests wrapping raw error parameter in Cause.fail inside Effect.tapError and Effect.catchTags',
            code: `import { Effect } from 'effect';\nEffect.tapError((failure) => Effect.logWarning('load failed', failure));\nEffect.catchTags({ Failed: (e) => Effect.logWarning('load', e) });`,
            errors: [
                { messageId: 'failure', line: 2, suggestions: [{ messageId: 'failure', output: `import { Cause, Effect } from 'effect';\nEffect.tapError((failure) => Effect.logWarning('load failed', Cause.fail(failure)));\nEffect.catchTags({ Failed: (e) => Effect.logWarning('load', e) });` }] },
                { messageId: 'failure', line: 3, suggestions: [{ messageId: 'failure', output: `import { Cause, Effect } from 'effect';\nEffect.tapError((failure) => Effect.logWarning('load failed', failure));\nEffect.catchTags({ Failed: (e) => Effect.logWarning('load', Cause.fail(e)) });` }] },
            ],
        },
        {
            name: 'suggests wrapping raw failure parameter in Cause.fail inside Effect.matchEffect onFailure',
            code: `import { Effect } from 'effect';\nEffect.matchEffect({ onFailure: (e) => Effect.logError(e), onSuccess: done });`,
            errors: [{ messageId: 'failure', line: 2, suggestions: [{ messageId: 'failure', output: `import { Cause, Effect } from 'effect';\nEffect.matchEffect({ onFailure: (e) => Effect.logError(Cause.fail(e)), onSuccess: done });` }] }],
        },
        { name: 'reports structured object literal passed directly as a log message argument', code: `import { Effect } from 'effect';\nEffect.logInfo('started', { port });`, errors: [{ messageId: 'field', line: 2 }] },
    ],
});
