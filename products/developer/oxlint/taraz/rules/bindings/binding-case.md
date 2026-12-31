# [BINDING_CASE]

`taraz/binding-case` inspects each binding's scope and definitions and reports declared names off the casing their kind takes.

## [01]-[REASON]

Casing tells a reader what a name holds before reading its declaration. Types and classes take PascalCase, values take camelCase or PascalCase (schemas, components, constructors), and module constants take UPPER_SNAKE_CASE. Callables are not constants and take camelCase or PascalCase at any scope. Private class members take value casings.

`taraz/binding-case` skips names another source states (imports, ambient declarations, bindings a shorthand property fills or reads) and names holding `$`. `no-underscore-dangle` handles leading and trailing underscores.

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
