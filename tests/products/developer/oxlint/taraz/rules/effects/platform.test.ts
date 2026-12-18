import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-ignored-exit-code', {
    valid: [{ name: 'allows reading exitCode from ChildProcessSpawner', code: `import { ChildProcessSpawner } from 'effect/process'; function* f() { const spawner = yield* ChildProcessSpawner.ChildProcessSpawner; yield* spawner.exitCode(command); }` }],
    invalid: [
        { name: 'reports spawner.string on a yielded ChildProcessSpawner service', code: `import { ChildProcessSpawner } from 'effect/process';\nfunction* f() { const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;\nyield* spawner.string(command); }`, errors: [{ messageId: 'ignored', line: 3 }] },
        { name: 'reports spawner.lines inside ChildProcessSpawner.use', code: `import { ChildProcessSpawner } from 'effect/process';\nconst a = ChildProcessSpawner.ChildProcessSpawner.use((spawner) =>\nspawner.lines(command));`, errors: [{ messageId: 'ignored', line: 3 }] },
        { name: 'reports destructuring string directly from yielded ChildProcessSpawner', code: `import { ChildProcessSpawner } from 'effect/process';\nfunction* g() {\nconst { string } = yield* ChildProcessSpawner.ChildProcessSpawner; }`, errors: [{ messageId: 'ignored', line: 3 }] },
        {
            name: 'reports spawner.string on a service taken from Effect.all',
            code: `import { Effect, Path } from 'effect';\nimport { ChildProcessSpawner } from 'effect/process';\nfunction* f() { const [path, spawner] = yield* Effect.all([Path.Path, ChildProcessSpawner.ChildProcessSpawner]);\nyield* spawner.string(command); }`,
            errors: [{ messageId: 'ignored', line: 4 }],
        },
    ],
});

testRule('no-joined-path', {
    valid: [
        { name: 'accepts a path from fileURLToPath', code: `import { readFile } from 'node:fs/promises'; import { fileURLToPath } from 'node:url'; readFile(fileURLToPath(import.meta.url));` },
        { name: 'accepts import.meta.filename', code: `import { readFile } from 'node:fs/promises'; readFile(import.meta.filename);` },
        { name: 'accepts a stripped module URL that no file call reads', code: `import { readFile } from 'node:fs/promises'; const key = import.meta.url.slice(7); readFile(other);` },
        { name: 'accepts a slice of another string', code: `import { readFile } from 'node:fs/promises'; readFile(input.slice(7));` },
        { name: 'accepts a file URL', code: `import { readFile } from 'node:fs/promises'; import { pathToFileURL } from 'node:url'; const file = pathToFileURL(path); readFile(file);` },
        { name: 'accepts a pathname that no file call reads', code: `import { readFile } from 'node:fs/promises'; import { pathToFileURL } from 'node:url'; const file = pathToFileURL(path); log(file.pathname, file.href);` },
        { name: 'accepts a glob below the module folder', code: `const a = \`\${import.meta.dirname}/**/*.ts\`;` },
        { name: 'accepts a join below the module folder', code: `const b = join(import.meta.dirname, "x");` },
        { name: 'accepts a web URL template', code: `const c = \`https://\${host}/x\`;` },
        { name: 'ignores the dirname of another meta property', code: `function Folder() { return new.target.dirname + '/module'; }` },
        { name: 'accepts the origin and pathname of a web URL', code: `const site = new URL('https://example.test'); const a = site.origin + site.pathname;` },
        { name: 'accepts the origin and pathname of a URL relative to the module', code: `const link = new URL('./page', import.meta.url); const b = link.origin + link.pathname;` },
        { name: 'accepts an origin and pathname of two URLs', code: `const file = new URL('file:///tmp/a'); const c = web.origin + file.pathname;` },
        { name: 'accepts a pathname written as file contents', code: `import { writeFile } from 'node:fs/promises'; const file = new URL('file:///tmp/a'); writeFile(file, file.pathname);` },
        { name: 'accepts a pathname written as contents through the fs namespace', code: `import * as fs from 'node:fs'; const file = new URL('file:///tmp/data'); fs.writeFileSync(other, file.pathname);` },
        { name: 'accepts a pathname passed to fs.glob as a pattern', code: `import * as fs from 'node:fs'; const file = new URL('file:///tmp/data'); fs.glob(file.pathname, onMatch);` },
        { name: 'accepts the pathname of an untyped parameter', code: `import { readFile } from 'node:fs/promises'; const load = (url) => readFile(url.pathname);` },
        { name: 'ignores a shadowed URL and readFile', code: `const load = (URL, readFile) => { const file = new URL('file:///x'); readFile(file.pathname); return file.origin + file.pathname; };` },
        { name: 'ignores a shadowed rename', code: `import { rename } from 'node:fs'; const file = new URL('file:///x'); const move = (rename) => rename(path, file.pathname);` },
        { name: 'ignores pathToFileURL of another package', code: `import { pathToFileURL } from 'custom'; const file = pathToFileURL(path); const key = file.origin + file.pathname;` },
        { name: 'accepts a URL whose href changes first', code: `const url = new URL('file:///before'); const address = url; address.href = 'https://example.test/page'; const key = url.origin + url.pathname;` },
        { name: 'accepts a URL another function can change first', code: `import { readFileSync } from 'node:fs'; const file = new URL('file:///before'); mutate(file); readFileSync(file.pathname);` },
        { name: 'accepts a web URL resolved against a file base', code: `import { readFile } from 'node:fs/promises'; const url = new URL('https://example.test/data', 'file:///fallback/'); readFile(url.pathname);` },
        { name: 'accepts another URL inside a validated Option.map', code: `import { Option } from 'effect'; import { fileURLToPath } from 'node:url'; const path = Option.liftThrowable(fileURLToPath)(entry); Option.map(path, () => { const url = new URL(site); return url.origin + url.pathname; });` },
        {
            name: 'accepts an Option.map after a fallback path',
            code: `import { Option } from 'effect'; import { fileURLToPath } from 'node:url'; const path = Option.liftThrowable(fileURLToPath)(entry).pipe(Option.orElse(() => Option.some('.'))); Option.map(path, () => { const url = new URL(entry); return url.origin + url.pathname; });`,
        },
        {
            name: 'accepts an Option.map after its validated property changes',
            code: `import { Option } from 'effect'; import { fileURLToPath } from 'node:url'; const resolved = next(); const path = Option.liftThrowable(fileURLToPath)(resolved.url); resolved.url = 'https://example.test/'; Option.map(path, () => { const url = new URL(resolved.url); return url.origin + url.pathname; });`,
        },
        { name: 'accepts an Option.map whose parameter shadows the validated URL', code: `import { Option } from 'effect'; import { fileURLToPath } from 'node:url'; const path = Option.liftThrowable(fileURLToPath)(entry); Option.map(path, entry => { const url = new URL(entry); return url.origin + url.pathname; });` },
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
            name: 'reports concatenating origin and pathname of a file URL in templates or binary expressions',
            code: `import { pathToFileURL } from "node:url";\nconst file = pathToFileURL(path);\nconst copy = file;\nconst a = \`\${file.origin}\${copy.pathname}\`;\nconst b = copy.origin + file["pathname"];`,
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
            code: `const a = \`\${import.meta.dirname}/x\`;\nconst b = import.meta.dirname + "/x";\nconst root = import.meta.dirname;\nconst c = [root, "x"].join("/");\nconst d = \`file://\${path}\`;`,
            errors: [
                { messageId: 'path', line: 1 },
                { messageId: 'path', line: 2 },
                { messageId: 'path', line: 4 },
                { messageId: 'url', line: 5 },
            ],
        },
        {
            name: 'suggests the file URL held in a constant',
            code: `import { readFile } from 'node:fs/promises';\nconst file = new URL('file:///a%20b');\nreadFile(file.pathname);`,
            errors: [{ messageId: 'pathname', line: 3, suggestions: [{ messageId: 'pathname', output: `import { readFile } from 'node:fs/promises';\nconst file = new URL('file:///a%20b');\nreadFile(file);` }] }],
        },
        {
            name: 'suggests the module URL',
            code: `import { readFile } from 'node:fs/promises';\nreadFile(new URL(import.meta.url).pathname);`,
            errors: [{ messageId: 'pathname', line: 2, suggestions: [{ messageId: 'pathname', output: `import { readFile } from 'node:fs/promises';\nreadFile(new URL(import.meta.url));` }] }],
        },
        {
            name: 'suggests a URL relative to the module through the fs namespace',
            code: `import * as fs from 'node:fs';\nfs.readFileSync(new URL('./c', import.meta.url).pathname);`,
            errors: [{ messageId: 'pathname', line: 2, suggestions: [{ messageId: 'pathname', output: `import * as fs from 'node:fs';\nfs.readFileSync(new URL('./c', import.meta.url));` }] }],
        },
        {
            name: 'suggests a relative URL for createReadStream',
            code: `import { createReadStream } from 'node:fs';\ncreateReadStream(new URL('data #1', import.meta.url).pathname);`,
            errors: [{ messageId: 'pathname', line: 2, suggestions: [{ messageId: 'pathname', output: `import { createReadStream } from 'node:fs';\ncreateReadStream(new URL('data #1', import.meta.url));` }] }],
        },
        {
            name: 'suggests a file URL for mkdtempDisposable',
            code: `import { mkdtempDisposable } from 'node:fs/promises';\nmkdtempDisposable(new URL('file:///tmp/session%20').pathname);`,
            errors: [{ messageId: 'pathname', line: 2, suggestions: [{ messageId: 'pathname', output: `import { mkdtempDisposable } from 'node:fs/promises';\nmkdtempDisposable(new URL('file:///tmp/session%20'));` }] }],
        },
        {
            name: 'suggests a converted URL for existsSync',
            code: `import { existsSync } from 'node:fs';\nimport { pathToFileURL } from 'node:url';\nexistsSync(pathToFileURL(name).pathname);`,
            errors: [{ messageId: 'pathname', line: 3, suggestions: [{ messageId: 'pathname', output: `import { existsSync } from 'node:fs';\nimport { pathToFileURL } from 'node:url';\nexistsSync(pathToFileURL(name));` }] }],
        },
        { name: 'reports a stripped module URL held in a constant', code: `import { readFile } from 'node:fs/promises';\nconst url = import.meta.url;\nconst file = url.replace('file://', ''); readFile(file);`, errors: [{ messageId: 'pathname', line: 3, suggestions: null }] },
        {
            name: 'reports a pathname as either path of a call that takes two',
            code: `import { pathToFileURL } from 'node:url';\nimport * as fs from 'node:fs';\nconst native = fs;\nconst path = pathToFileURL(source).pathname;\nconst move = native.promises.rename;\nmove(path, new URL('child', 'file:///tmp/').pathname);\nfs.copyFileSync(from, path);\nnative.link(from, path, done);`,
            errors: [
                { messageId: 'pathname', line: 6, suggestions: null },
                {
                    messageId: 'pathname',
                    line: 6,
                    suggestions: [
                        {
                            messageId: 'pathname',
                            output: `import { pathToFileURL } from 'node:url';\nimport * as fs from 'node:fs';\nconst native = fs;\nconst path = pathToFileURL(source).pathname;\nconst move = native.promises.rename;\nmove(path, new URL('child', 'file:///tmp/'));\nfs.copyFileSync(from, path);\nnative.link(from, path, done);`,
                        },
                    ],
                },
                { messageId: 'pathname', line: 7, suggestions: null },
                { messageId: 'pathname', line: 8, suggestions: null },
            ],
        },
        {
            name: 'reports the origin and pathname of a URL validated inside Option.map',
            code: `import { Option } from 'effect';\nimport { fileURLToPath } from 'node:url';\nconst resolved = next();\nOption.map(Option.liftThrowable(fileURLToPath)(resolved.url), () => { const url = new URL(resolved.url); return url.origin + url.pathname; });`,
            errors: [{ messageId: 'origin', line: 4 }],
        },
    ],
});
