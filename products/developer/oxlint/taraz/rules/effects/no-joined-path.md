# [NO_JOINED_PATH]

`taraz/no-joined-path` reports file paths and file URLs built from text.

## [01]-[REASON]

Join filesystem paths with `node:path` or `Path.Path`. A file URL has the origin `"null"`, and its pathname retains escapes such as `%20`. Pass the URL to Node, use `href` for its serialized form, or call `fileURLToPath` for a native path.

Node supplies `import.meta.dirname` and `import.meta.filename` as filesystem paths. Removing `file://` from a module URL before a filesystem call leaves the encoding intact. URL calculations can use `pathname` directly.

A URL counts as a file URL when its text says so, when `pathToFileURL` built it, once `fileURLToPath` took it or its text, and behind a test that its `protocol` is `file:`.

## [02]-[REFUSED]

```ts
const path = `${import.meta.dirname}/report #1`;
const file = new URL(`file://${path}`);
const key = file.origin + file.pathname;
await readFile(file.pathname);
```

## [03]-[ACCEPTED]

```ts
import { readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const file = pathToFileURL(join(import.meta.dirname, 'report #1'));
const key = file.href;
await readFile(file);
```

## [04]-[FIX]

Editors suggest passing the file URL itself where a file system call reads its `pathname`.
