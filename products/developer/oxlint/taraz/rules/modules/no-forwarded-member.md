# [NO_FORWARDED_MEMBER]

`taraz/no-forwarded-member` reports an exported member or accessor that forwards a value its owner or importer holds.

## [01]-[REASON]

Forwarding an imported name or an accessible owner's member gives one value a second path. Analysis follows nested public objects and arrays, including renamed properties of an imported module namespace. Accessors that expose data from private receivers or provide a setter define their own public contracts.

Records gathering imported values under keys of their own are tables and pass. Records repeating imported names create a second path to each value.

When `Color.alpha(text)` forwards its arguments unchanged to the public factory and reads a public result member, call `Color.parse(text).alpha` directly.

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
import { CsvCodec } from 'csv';
import { JsonCodec } from 'json';

export const codecs = { csv: CsvCodec, json: JsonCodec } as const;
```

Accessors can expose channel counts and keep their devices private.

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
