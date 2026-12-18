import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-undetached-listener', {
    valid: [
        {
            name: 'allows paired process listeners, signal-managed listeners, once listeners, and top-level process.on',
            code: `const a = () => { process.on('exit', stop); return () => process.off('exit', stop); }; const b = (signal) => { window.addEventListener('x', run, { signal }); }; const c = () => { document.addEventListener('focus', handle, { once: true }); process.once('exit', handle); const controller = new AbortController(); addEventListener('focus', handle, { signal: controller.signal }); return () => controller.abort(); }; const d = () => { const signal = AbortSignal.timeout(100); window.addEventListener('focus', handle, { signal }); }; process.on('exit', stop);`,
        },
        {
            name: 'allows equivalent host aliases, matching capture options, self-detaching handlers, dynamic options, and nullish handlers',
            code: `import proc from 'node:process'; import * as p from 'node:process'; const a = (handler) => { window.addEventListener('focus', handler, { capture: true, passive: true }); return () => globalThis.removeEventListener(\`focus\`, handler, true); }; const b = (options) => window.addEventListener('focus', handle, options); const c = () => { const kind = 'focus'; window.addEventListener(kind, handle); return () => window.removeEventListener('focus', handle, { passive: true }); }; const d = () => { window.addEventListener('focus', function handle() { window.removeEventListener('focus', handle); }); }; const e = (handle) => { const same = handle; window.addEventListener('focus', same); return () => window.removeEventListener('focus', handle); }; const f = (handler) => { proc.on('exit', handler); p.default.on('beforeExit', handler); return () => { process.off('exit', handler); process.off('beforeExit', handler); }; }; const host = window; const g = (handler) => { host.addEventListener('focus', handler); navigation.addEventListener('navigate', handler); return () => { self.removeEventListener('focus', handler); window.navigation.removeEventListener('navigate', handler); }; }; const h = () => { window.addEventListener('focus', null); document.addEventListener('focus', undefined); };`,
        },
        { name: 'allows shadowed window and non-global event emitter removals', code: `const listen = (window) => window.addEventListener('focus', handle); widget.off('focus', () => true);` },
    ],
    invalid: [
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
