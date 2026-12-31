# [ERROR_CLASS_NAME]

`taraz/error-class-name` requires the `Error` suffix on error classes.

## [01]-[REASON]

Error classes share one suffix; readers and `catchTag` arms recognize a failure type by its name.

## [02]-[REFUSED]

```ts
import { Schema } from 'effect';

class Missing extends Schema.TaggedError<Missing>()('Missing', {}) {}
```

## [03]-[ACCEPTED]

```ts
import { Schema } from 'effect';

class ReadError extends Schema.TaggedError<ReadError>()('ReadError', {}) {}
```

## [04]-[FIX]

For unexported classes, editors suggest adding the suffix to the class and its reads in the module.
