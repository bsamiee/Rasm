# [NO_REDUNDANT_SCHEMA_TYPE]

`taraz/no-redundant-schema-type` reports a private alias for the decoded type of a schema.

## [01]-[REASON]

Read the decoded type from its schema or its derived case or field. Exported aliases, aliases with more than one reader, heritage clauses, and readers where another binding shadows the schema retain the type declaration.

## [02]-[REFUSED]

```ts
import { Schema } from 'effect';

const Page = Schema.Struct({ title: Schema.String });
type Input = typeof Page.Type;

export const titleOf = (page: Input) => page.title;
```

## [03]-[ACCEPTED]

```ts
import { Schema } from 'effect';

const Page = Schema.Struct({ title: Schema.String });

export const titleOf = (page: typeof Page.Type) => page.title;
```

## [04]-[FIX]

`oxlint --fix` writes `typeof` at the only reader of the alias and removes the alias.
