# [BINDING_CASE]

`taraz/binding-case` reports a declared name off the casing its kind takes, reading each binding's scope and definitions.

## [01]-[REASON]

Casing tells a reader what a name holds before its declaration is read. Types and classes take PascalCase, values take camelCase or PascalCase (schemas, components, constructors), and module values also take UPPER_SNAKE_CASE for constants. Callables take camelCase or PascalCase at any scope, as a function is no constant. Private class members take the value casings.

Names another source states pass unread: imports, ambient declarations, bindings a shorthand property fills or reads, and names holding `$`. Leading and trailing underscores are left to `no-underscore-dangle`.

## [02]-[REFUSED]

```ts
type item_row = { readonly id: string };
const RENDER = (name: string) => `<${name}/>`;
const read = (file_name: string) => file_name;
```

## [03]-[ACCEPTED]

```ts
type ItemRow = { readonly id: string };
const render = (name: string) => `<${name}/>`;
const MAX_DEPTH = 3;
const Item = Schema.Struct({ id: Schema.String });
const read = (fileName: string) => fileName;
```

## [04]-[FIX]

Fixes rename an unexported binding and every read when the new name collides with no binding in reach.
