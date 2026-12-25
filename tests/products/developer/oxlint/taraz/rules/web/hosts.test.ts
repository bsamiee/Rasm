import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-composed-eval', {
    valid: [
        { name: 'accepts text that arrives whole', code: `const evaluate = (code) => new Function(code)(); const run = (code) => eval(code);` },
        { name: 'accepts constant text and values passed as arguments', code: `const HEAD = 'use strict;'; const read = (name) => new globalThis.Function('settings', 'name', HEAD + 'return settings[name]')(settings, name);` },
        { name: 'accepts a function given to a timer', code: `setTimeout(refresh, 100); setInterval(() => refresh(), 100);` },
        { name: 'ignores functions of these names the module binds', code: `import { eval as run, Function } from './engine'; const make = (name) => new Function('return ' + name);` },
        { name: 'accepts the name in a type or a test', code: `const isCallable = (value: unknown): value is Function => value instanceof Function;` },
    ],
    invalid: [
        ...[
            ['a template', 'new Function(`return settings.${name}`)'],
            ['a concatenation', `new Function('return ' + name)`],
            ['a join', `new Function(names.join(', '), 'return 1')`],
            ['text read from elsewhere', 'new Function(settings.code)'],
            ['a parameter that changed', `(name = 'return ' + name, new Function(name))`],
            ['text reached through globalThis', 'new globalThis.Function(`return ${name}`)'],
            ['text called without new', 'Function(`return ${name}`)'],
            ['text given to eval', 'eval(`settings.${name}`)'],
            ['text given to a held eval', '(0, eval)(`settings.${name}`)'],
        ].map(([form, code]) => ({ name: `reports ${form}`, code: `const run = (name) => ${code};`, errors: [{ messageId: 'composed', line: 1 }] })),
        {
            name: 'reports a string given to a timer',
            code: `setTimeout('refresh()', 100);\nwindow.setInterval(\`refresh()\`, 100);`,
            errors: [
                { messageId: 'timer', line: 1, data: { name: 'setTimeout' } },
                { messageId: 'timer', line: 2, data: { name: 'setInterval' } },
            ],
        },
    ],
});

testRule('no-eval-worker', {
    valid: [
        { name: 'accepts a worker of a module URL', code: `new Worker(new URL('./worker.ts', import.meta.url), { name: 'x' });` },
        { name: 'accepts an eval option a later field turns off', code: `import { Worker } from 'node:worker_threads'; new Worker(path, { eval: true, ...options, eval: false });` },
        { name: 'accepts an eval option of zero', code: `import { Worker } from 'node:worker_threads'; new Worker(new URL('./worker.mts', import.meta.url), { eval: 0 });` },
        { name: 'accepts an eval option negated to false', code: `import { Worker } from 'node:worker_threads'; new Worker(path, { eval: !true });` },
        { name: 'accepts a path joined from a held prefix', code: `const prefix = './workers/'; new Worker(prefix + moduleName);` },
        { name: 'accepts an object URL of a response blob', code: `const bundle = await response.blob(); new Worker(URL.createObjectURL(bundle));` },
        { name: 'accepts an object URL of binary parts', code: `const bundle = new Blob([await response.arrayBuffer()]); new Worker(URL.createObjectURL(bundle));` },
    ],
    invalid: [
        {
            name: 'reports node:worker_threads and worker_threads constructed with truthy eval options',
            code: `import { Worker as Thread } from 'node:worker_threads';\nimport * as threads from 'worker_threads';\nnew Thread(source, { eval: true });\nnew threads.Worker(source, { eval: 1 });\nnew Thread(body, { eval: !false });`,
            errors: [
                { messageId: 'evaluated', line: 3 },
                { messageId: 'evaluated', line: 4 },
                { messageId: 'evaluated', line: 5 },
            ],
        },
        {
            name: 'reports Worker and SharedWorker constructed from data URLs or inline text Blobs',
            code: `import { Worker } from "node:worker_threads";\nimport { URL } from "node:url";\nconst scheme = "data:";\nnew globalThis.SharedWorker(new URL("data:text/javascript,0"));\nnew Worker(new URL(URL.createObjectURL(new Blob(["self.close()"]))));\nnew Worker(URL.parse("data:text/javascript,0")!);\nnew Worker(\`data:text/javascript,\${encodeURIComponent(body)}\`);\nnew SharedWorker(scheme + mediaType + "," + content);`,
            errors: [
                { messageId: 'evaluated', line: 4 },
                { messageId: 'evaluated', line: 5 },
                { messageId: 'evaluated', line: 6 },
                { messageId: 'evaluated', line: 7 },
                { messageId: 'evaluated', line: 8 },
            ],
        },
    ],
});

testRule('no-undetached-listener', {
    valid: [
        { name: 'accepts a process listener its cleanup removes', code: `const a = () => { process.on('exit', stop); return () => process.off('exit', stop); };` },
        { name: 'accepts a listener under a signal', code: `const b = (signal) => { window.addEventListener('x', run, { signal }); };` },
        { name: 'accepts a process listener at module level', code: `process.on('exit', stop);` },
        { name: 'accepts a DOM listener that runs once', code: `const listen = () => { document.addEventListener('focus', handle, { once: true }); };` },
        { name: 'accepts a process listener that runs once', code: `const listen = () => { process.once('exit', handle); };` },
        { name: 'accepts a listener whose controller aborts', code: `const listen = () => { const controller = new AbortController(); addEventListener('focus', handle, { signal: controller.signal }); return () => controller.abort(); };` },
        { name: 'accepts a listener under a timeout signal', code: `const listen = () => { const signal = AbortSignal.timeout(100); window.addEventListener('focus', handle, { signal }); };` },
        { name: 'accepts cleanup through globalThis with the same capture', code: `const listen = (handler) => { window.addEventListener('focus', handler, { capture: true, passive: true }); return () => globalThis.removeEventListener(\`focus\`, handler, true); };` },
        { name: 'accepts options held outside the module', code: `const listen = (options) => window.addEventListener('focus', handle, options);` },
        { name: 'accepts cleanup of an event held in a constant', code: `const listen = () => { const kind = 'focus'; window.addEventListener(kind, handle); return () => window.removeEventListener('focus', handle, { passive: true }); };` },
        { name: 'accepts a listener that removes itself', code: `const listen = () => { window.addEventListener('focus', function handle() { window.removeEventListener('focus', handle); }); };` },
        { name: 'accepts a null listener', code: `const listen = () => { window.addEventListener('focus', null); };` },
        { name: 'accepts an undefined listener', code: `const listen = () => { document.addEventListener('focus', undefined); };` },
        { name: 'accepts a listener held under another name', code: `const listen = (handle) => { const same = handle; window.addEventListener('focus', same); return () => window.removeEventListener('focus', handle); };` },
        { name: 'accepts cleanup of a listener on imported process', code: `import proc from 'node:process'; const listen = (handler) => { proc.on('exit', handler); return () => process.off('exit', handler); };` },
        { name: 'accepts cleanup of a listener on the default of a process namespace', code: `import * as p from 'node:process'; const listen = (handle) => { p.default.on('exit', handle); return () => process.off('exit', handle); };` },
        { name: 'accepts cleanup through self of a held window', code: `const host = window; const listen = (handler) => { host.addEventListener('focus', handler); return () => self.removeEventListener('focus', handler); };` },
        { name: 'accepts cleanup of a navigation listener', code: `const listen = (handler) => { navigation.addEventListener('navigate', handler); return () => window.navigation.removeEventListener('navigate', handler); };` },
        { name: 'ignores a removal from another emitter', code: `widget.off('focus', () => true);` },
    ],
    invalid: [
        { name: 'reports a listener whose cleanup removes another parameter', code: `const swap = (first, second) => { window.addEventListener('x', first); window.removeEventListener('x', second); };`, errors: [{ messageId: 'attached', line: 1 }] },
        {
            name: 'reports undetached process.on inside a function and newly allocated removal callbacks on process or window',
            code: `const a = () => {\nprocess.on('exit', stop); };\nprocess.off('x', () => stop());\nwindow.removeEventListener('blur', () => refresh());`,
            errors: [
                { messageId: 'attached', line: 2 },
                { messageId: 'unmatched', line: 3 },
                { messageId: 'unmatched', line: 4 },
            ],
        },
        { name: 'reports listener whose cleanup targets a different host object', code: `const listen = (handler) => {\nwindow.addEventListener('focus', handler);\nreturn () => document.removeEventListener('focus', handler); };`, errors: [{ messageId: 'attached', line: 2 }] },
        { name: 'reports listener whose cleanup removes a different event name', code: `const listen = (handler) => {\nwindow.addEventListener('focus', handler);\nreturn () => window.removeEventListener('blur', handler); };`, errors: [{ messageId: 'attached', line: 2 }] },
        { name: 'reports listener whose cleanup mismatches the capture option', code: `const listen = (handler) => {\nwindow.addEventListener('focus', handler, true);\nreturn () => window.removeEventListener('focus', handler, { capture: false }); };`, errors: [{ messageId: 'attached', line: 2 }] },
        { name: 'reports listener whose cleanup references a shadowed handler parameter', code: `const listen = (handler) => {\nwindow.addEventListener('focus', handler);\nreturn (handler) => window.removeEventListener('focus', handler); };`, errors: [{ messageId: 'attached', line: 2 }] },
        {
            name: 'reports nullish signals, ignored process options, and AbortControllers whose abort() is never called',
            code: `const options = { signal: null };\nconst a = (signal) => {\nwindow.addEventListener('focus', handle, { signal: undefined, once: false });\ndocument.addEventListener('focus', handle, { signal, ...other, signal: null, once: false });\nprocess.on('exit', handle, { once: true, signal });\nwindow.addEventListener('focus', handle, options);\n};\nconst b = () => {\nconst controller = new AbortController();\nvoid controller.abort;\nwindow.addEventListener('focus', handle, { signal: controller.signal });\ndocument.addEventListener('focus', handle, { signal: new AbortController().signal });\n};`,
            errors: [
                { messageId: 'attached', line: 3 },
                { messageId: 'attached', line: 4 },
                { messageId: 'attached', line: 5 },
                { messageId: 'attached', line: 6 },
                { messageId: 'attached', line: 11 },
                { messageId: 'attached', line: 12 },
            ],
        },
        {
            name: 'reports imported node:process prependListener, optional visualViewport listener, and cleanup registered before an exported arrow installer',
            code: `import proc from 'node:process';\nimport * as p from 'node:process';\nconst a = (handler) => {\nproc.prependListener('exit', handler);\nreturn () => process.removeListener('beforeExit', handler); };\nconst b = () => globalThis.visualViewport?.addEventListener('resize', refresh);\nconst c = () => p.default.prependListener('exit', stop);\nwindow.removeEventListener('focus', stable);\nexport const install = () => window.addEventListener('focus', stable);`,
            errors: [
                { messageId: 'attached', line: 4 },
                { messageId: 'attached', line: 6 },
                { messageId: 'attached', line: 7 },
                { messageId: 'attached', line: 9 },
            ],
        },
    ],
});
