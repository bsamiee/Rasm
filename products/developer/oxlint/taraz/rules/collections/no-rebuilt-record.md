# [NO_REBUILT_RECORD]

`taraz/no-rebuilt-record` reports a record taken apart into entries only to replace each value under its own key.

## [01]-[REASON]

Entries and pairs carry keys the callback returns unchanged. `Record.map` keeps the keys and their types and passes the value and its key. A callback that renames a key keeps the entry list.

## [02]-[REFUSED]

```ts
import { Record } from 'effect';

const sizes = Record.fromEntries(Record.toEntries(rows).map(([key, value]) => [key, value.length]));
```

## [03]-[ACCEPTED]

```ts
import { Record } from 'effect';

const sizes = Record.map(rows, (value) => value.length);
```

## [04]-[FIX]

`oxlint --fix` writes `Record.map` and keeps the key parameter where the callback reads it. `Object.entries` is reported in modules importing Effect values.
