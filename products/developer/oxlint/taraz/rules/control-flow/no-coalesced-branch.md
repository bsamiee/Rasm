# [NO_COALESCED_BRANCH]

`taraz/no-coalesced-branch` reports a choice among values written as ternaries joined by `??`.

## [01]-[REASON]

Each ternary returns `undefined` for its untaken branch, and the next ternary tests again. Branches taken with nullish values fall through, and readers compare every test to learn one holds. Read the value from a table by key, or match the value every test reads.

One ternary before a fallback passes when its value can be absent on its own. Tests for `undefined` or `null` that map an optional value pass.

## [02]-[REFUSED]

```ts
const size = (entry.type === 'file' ? entry.bytes : undefined) ?? (entry.type === 'folder' ? entry.count : undefined);
```

## [03]-[ACCEPTED]

```ts
import { Match } from 'effect';

const size = Match.value(entry).pipe(
    Match.discriminators('type')({ file: ({ bytes }) => bytes, folder: ({ count }) => count }),
    Match.orElse(() => undefined),
);
const url = (isCurrent ? release.sourceUrl : undefined) ?? fallback;
```
