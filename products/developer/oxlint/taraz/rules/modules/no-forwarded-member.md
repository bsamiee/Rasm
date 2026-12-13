# [NO_FORWARDED_MEMBER]

`taraz/no-forwarded-member` reports an exported member or accessor that forwards a value its owner or importer already holds.

## [01]-[REASON]

A member holding an imported name or another object's member gives one value a second path, so readers split across both. Readers import the value from its declaring module or take it from its owner. A local value read by the member alone belongs inside the member.

## [02]-[REFUSED]

```ts
import { b, Owner } from 'x';

const a = () => 1;
const X = { a, b, c: Owner.c } as const;
export { X };
```

## [03]-[ACCEPTED]

```ts
const X = { a: () => 1 } as const;
export { X };
```

## [04]-[FIX]

Editors offer a suggestion that moves a local value read by the member alone into the member.
