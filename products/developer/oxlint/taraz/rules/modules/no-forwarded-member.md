# [NO_FORWARDED_MEMBER]

`taraz/no-forwarded-member` reports an exported member or accessor that forwards a value its owner or importer already holds.

## [01]-[REASON]

Forwarding an imported name or an accessible owner's member gives one value a second path. The rule follows nested public objects and arrays, including renamed properties of an imported module namespace. Accessors that expose data from private receivers or provide a setter define their own public contracts.

A record that gathers imported values under keys of its own is a table, and passes. A record that repeats their names is a second path to each.

Call `Color.parse(text).alpha` directly when `Color.alpha(text)` only passes its arguments unchanged to the public factory and reads its public result member.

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

```ts
import { AcrobatProduct } from 'acrobat';
import { PhotoshopProduct } from 'photoshop';

export const products = { acrobat: AcrobatProduct, photoshop: PhotoshopProduct } as const;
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

`oxlint --fix` moves a local initializer into its only object member when the move preserves evaluation order and scope.
