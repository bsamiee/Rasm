# [NO_JOINED_PATH]

`taraz/no-joined-path` reports file paths and file URLs built from text.

## [01]-[REASON]

A path joined with `/` ignores the host separator, and a `file://` URL built from text leaves reserved characters such as spaces and `#` unescaped. `join` of `node:path` or `Path.Path` builds paths, and `pathToFileURL`, `fileURLToPath`, `toFileUrl`, and `fromFileUrl` convert between paths and URLs. Glob patterns and `https://` URLs stay text.

## [02]-[REFUSED]

```ts
const a = `${import.meta.dirname}/x`;
const b = [root, 'x'].join('/');
const c = `file://${path}`;
```

## [03]-[ACCEPTED]

```ts
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const a = join(import.meta.dirname, 'x');
const c = pathToFileURL(path);
const glob = `${import.meta.dirname}/**/*.ts`;
```
