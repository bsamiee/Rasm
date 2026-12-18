import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-eval-worker', {
    valid: [
        {
            name: 'allows module URL workers, falsy eval options, non-inline blobs, and non-data paths',
            code: `import { Worker } from 'node:worker_threads'; new Worker(new URL('./worker.ts', import.meta.url), { name: 'x' }); new Worker(path, { eval: true, ...options, eval: false }); new Worker(new URL('./worker.mts', import.meta.url), { eval: 0 }); new Worker(path, { eval: !true }); const prefix = './workers/'; new Worker(prefix + moduleName);`,
        },
        {
            name: 'allows object URLs from binary response blobs and shadowed Worker or URL constructors',
            code: `const open = (Worker, URL, source, blob) => [new Worker(source, { eval: true }), new SharedWorker(URL.createObjectURL(blob))]; const fromResponse = async (response) => { const bundle = await response.blob(); new Worker(URL.createObjectURL(bundle)); const binary = new Blob([await response.arrayBuffer()]); new Worker(URL.createObjectURL(binary)); };`,
        },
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
            code: 'import { Worker } from "node:worker_threads";\nimport { URL } from "node:url";\nconst scheme = "data:";\nnew globalThis.SharedWorker(new URL("data:text/javascript,0"));\nnew Worker(new URL(URL.createObjectURL(new Blob(["self.close()"]))));\nnew Worker(URL.parse("data:text/javascript,0")!);\nnew Worker(`data:text/javascript,${encodeURIComponent(body)}`);\nnew SharedWorker(scheme + mediaType + "," + content);',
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
