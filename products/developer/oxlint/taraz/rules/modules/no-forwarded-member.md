# [NO_FORWARDED_MEMBER]

`taraz/no-forwarded-member` reports an exported member or accessor that forwards a value its owner or importer already holds.

## [01]-[REASON]

Forwarding an imported name or a public owner's member gives one value a second path. The rule follows nested public objects and reports copied module namespaces. A property that a later assignment replaces does not become part of the exported value. Accessors that expose data from private receivers define their own public contracts.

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

Accessors can expose channel counts while keeping their devices private.

```ts
export class Transform {
    readonly #device = open();

    get inputChannels() {
        return this.#device.inputChannels;
    }
}
```

## [04]-[FIX]

Editors suggest moving a local initializer into its only object member when the move preserves evaluation order and scope.
