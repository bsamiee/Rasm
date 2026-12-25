# [NO_COALESCED_BRANCH]

`taraz/no-coalesced-branch` reports a choice among several values written as ternaries joined by `??`.

## [01]-[REASON]

Each ternary gives `undefined` for the branch not taken, so the next one tests again. A branch taken with a nullish value falls through too, and the reader compares every test to learn that one of them holds. Read the value from a table by key, or match the value every test reads.

One ternary before a fallback passes, as its value can be absent on its own. So does a test for `undefined` or `null` that maps an optional value.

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
