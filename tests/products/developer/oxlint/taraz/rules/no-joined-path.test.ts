import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-joined-path', {
    valid: [
        {
            name: 'allows fileURLToPath, import.meta.filename, and URL objects passed directly to node:fs',
            code: `import { readFile } from 'node:fs/promises'; import { fileURLToPath, pathToFileURL } from 'node:url'; readFile(fileURLToPath(import.meta.url)); readFile(import.meta.filename); const file = pathToFileURL(path); readFile(file); readFile(fileURLToPath(file)); log(file.pathname, file.href);`,
        },
        { name: 'allows glob templates, path.join, and non-file URL schemes', code: 'const a = `${import.meta.dirname}/**/*.ts`; const b = join(import.meta.dirname, "x"); const c = `https://${host}/x`;' },
        {
            name: 'allows reading origin + pathname on non-file URLs and writing pathname as file contents',
            code: `import { writeFile } from 'node:fs/promises'; const site = new URL('https://example.test'); const link = new URL('./page', import.meta.url); const a = site.origin + site.pathname; const b = link.origin + link.pathname; const file = new URL('file:///tmp/a'); writeFile(file, file.pathname); const c = web.origin + file.pathname;`,
        },
        {
            name: 'allows shadowed URL, readFile, or rename bindings and non-builtin pathToFileURL',
            code: `import { pathToFileURL } from 'custom'; import { rename } from 'node:fs'; const customFile = pathToFileURL(path); const key = customFile.origin + customFile.pathname; const load = (URL, readFile) => { const file = new URL('file:///x'); readFile(file.pathname); return file.origin + file.pathname; }; const moved = new URL('file:///x'); const move = (rename) => rename(path, moved.pathname);`,
        },
        {
            name: 'allows fs.glob, unknown url parameters, and URLs mutated before pathname or origin reads',
            code: `import * as fs from 'node:fs'; import { readFile } from 'node:fs/promises'; const file = new URL('file:///tmp/data'); fs.writeFileSync(other, file.pathname); fs.glob(file.pathname, onMatch); const load = (url) => readFile(url.pathname); const mutable = new URL('file:///before'); const address = mutable; address.href = 'https://example.test/page'; const key = mutable.origin + mutable.pathname; const mutated = new URL('file:///before'); mutate(mutated); fs.readFileSync(mutated.pathname);`,
        },
        {
            name: 'allows https URL resolved against a file fallback base and non-file Option.map paths',
            code: `import { Option } from 'effect'; import { readFile } from 'node:fs/promises'; import { fileURLToPath } from 'node:url'; const url = new URL('https://example.test/data', 'file:///fallback/'); readFile(url.pathname); const path = Option.liftThrowable(fileURLToPath)(entry).pipe(Option.orElse(() => Option.some('.'))); Option.map(path, () => { const inner = new URL(entry); return inner.origin + inner.pathname; });`,
        },
        {
            name: 'allows Option.map when the validated URL property is reassigned or shadowed by the callback parameter',
            code: `import { Option } from 'effect'; import { fileURLToPath } from 'node:url'; const resolved = next(); const path = Option.liftThrowable(fileURLToPath)(resolved.url); resolved.url = 'https://example.test/'; Option.map(path, () => { const url = new URL(resolved.url); return url.origin + url.pathname; }); const other = Option.liftThrowable(fileURLToPath)(entry); Option.map(other, (entry) => { const url = new URL(entry); return url.origin + url.pathname; });`,
        },
    ],
    invalid: [
        {
            name: 'reports stripping file:// prefix from import.meta.url or a file URL href before fs readFile',
            code: `import { readFile } from 'node:fs/promises';\nconst url = import.meta.url;\nreadFile(url.slice(7));\nreadFile(url.replace('file://', ''));\nconst href = new URL('./data', import.meta.url).href;\nreadFile(href.substring(7));`,
            errors: [
                { messageId: 'pathname', line: 3, suggestions: null },
                { messageId: 'pathname', line: 4, suggestions: null },
                { messageId: 'pathname', line: 6, suggestions: null },
            ],
        },
        {
            name: 'suggests passing the file URL directly instead of its pathname to fs APIs',
            code: `import { readFile } from 'node:fs/promises';\nimport * as fs from 'node:fs';\nconst file = new URL('file:///a%20b');\nreadFile(file.pathname);\nfs.readFileSync(new URL('./c', import.meta.url).pathname);`,
            errors: [
                { messageId: 'pathname', line: 4, suggestions: [{ messageId: 'pathname', output: `import { readFile } from 'node:fs/promises';\nimport * as fs from 'node:fs';\nconst file = new URL('file:///a%20b');\nreadFile(file);\nfs.readFileSync(new URL('./c', import.meta.url).pathname);` }] },
                { messageId: 'pathname', line: 5, suggestions: [{ messageId: 'pathname', output: `import { readFile } from 'node:fs/promises';\nimport * as fs from 'node:fs';\nconst file = new URL('file:///a%20b');\nreadFile(file.pathname);\nfs.readFileSync(new URL('./c', import.meta.url));` }] },
            ],
        },
        {
            name: 'reports pathname in both source and destination slots of two-path fs operations',
            code: `import { pathToFileURL } from 'node:url';\nimport * as fs from 'node:fs';\nconst native = fs;\nconst path = pathToFileURL(source).pathname;\nconst move = native.promises.rename;\nmove(path, new URL('child', 'file:///tmp/').pathname);\nfs.copyFileSync(from, path);`,
            errors: [
                { messageId: 'pathname', line: 6, suggestions: null },
                {
                    messageId: 'pathname',
                    line: 6,
                    suggestions: [
                        { messageId: 'pathname', output: `import { pathToFileURL } from 'node:url';\nimport * as fs from 'node:fs';\nconst native = fs;\nconst path = pathToFileURL(source).pathname;\nconst move = native.promises.rename;\nmove(path, new URL('child', 'file:///tmp/'));\nfs.copyFileSync(from, path);` },
                    ],
                },
                { messageId: 'pathname', line: 7, suggestions: null },
            ],
        },
        {
            name: 'suggests passing URL directly to createReadStream, mkdtempDisposable, and existsSync',
            code: `import { createReadStream, existsSync } from 'node:fs';\nimport { mkdtempDisposable } from 'node:fs/promises';\nimport { pathToFileURL } from 'node:url';\ncreateReadStream(new URL('data #1', import.meta.url).pathname);\nmkdtempDisposable(new URL('file:///tmp/session%20').pathname);\nexistsSync(pathToFileURL(name).pathname);`,
            errors: [
                {
                    messageId: 'pathname',
                    line: 4,
                    suggestions: [
                        {
                            messageId: 'pathname',
                            output: `import { createReadStream, existsSync } from 'node:fs';\nimport { mkdtempDisposable } from 'node:fs/promises';\nimport { pathToFileURL } from 'node:url';\ncreateReadStream(new URL('data #1', import.meta.url));\nmkdtempDisposable(new URL('file:///tmp/session%20').pathname);\nexistsSync(pathToFileURL(name).pathname);`,
                        },
                    ],
                },
                {
                    messageId: 'pathname',
                    line: 5,
                    suggestions: [
                        {
                            messageId: 'pathname',
                            output: `import { createReadStream, existsSync } from 'node:fs';\nimport { mkdtempDisposable } from 'node:fs/promises';\nimport { pathToFileURL } from 'node:url';\ncreateReadStream(new URL('data #1', import.meta.url).pathname);\nmkdtempDisposable(new URL('file:///tmp/session%20'));\nexistsSync(pathToFileURL(name).pathname);`,
                        },
                    ],
                },
                {
                    messageId: 'pathname',
                    line: 6,
                    suggestions: [
                        {
                            messageId: 'pathname',
                            output: `import { createReadStream, existsSync } from 'node:fs';\nimport { mkdtempDisposable } from 'node:fs/promises';\nimport { pathToFileURL } from 'node:url';\ncreateReadStream(new URL('data #1', import.meta.url).pathname);\nmkdtempDisposable(new URL('file:///tmp/session%20').pathname);\nexistsSync(pathToFileURL(name));`,
                        },
                    ],
                },
            ],
        },
        {
            name: 'reports concatenating origin and pathname of a file URL in templates or binary expressions',
            code: 'import { pathToFileURL } from "node:url";\nconst file = pathToFileURL(path);\nconst copy = file;\nconst a = `${file.origin}${copy.pathname}`;\nconst b = copy.origin + file["pathname"];',
            errors: [
                { messageId: 'origin', line: 4 },
                { messageId: 'origin', line: 5 },
            ],
        },
        {
            name: 'reports origin + pathname when the URL string was already proved a file URL via Option.liftThrowable(fileURLToPath)',
            code: `import { Option } from 'effect';\nimport { fileURLToPath } from 'node:url';\nconst resolved = next();\nconst input = Option.liftPredicate(resolved.url, allowed);\nconst path = Option.flatMap(input, Option.liftThrowable(fileURLToPath)).pipe(Option.filter(owned));\nOption.map(path, () => { const url = new URL(resolved.url); return url.origin + url.pathname; });`,
            errors: [{ messageId: 'origin', line: 6 }],
        },
        {
            name: 'reports paths joined from import.meta.dirname via template, concatenation, or slash join, and file:// template URLs',
            code: 'const a = `${import.meta.dirname}/x`;\nconst b = import.meta.dirname + "/x";\nconst root = import.meta.dirname;\nconst c = [root, "x"].join("/");\nconst d = `file://${path}`;',
            errors: [
                { messageId: 'path', line: 1 },
                { messageId: 'path', line: 2 },
                { messageId: 'path', line: 4 },
                { messageId: 'url', line: 5 },
            ],
        },
    ],
});
