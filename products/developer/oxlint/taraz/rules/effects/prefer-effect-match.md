# [PREFER_EFFECT_MATCH]

`taraz/prefer-effect-match` expresses repeated literal decisions over the same value in one place.

## [01]-[REASON]

`Match` can check exhaustiveness and narrow each arm. A typed lookup also works for constant results. The rule reports a chain once and skips repeated calls, since each call could produce a different value.

## [02]-[REFUSED]

```ts
const run = (mode: Mode) => mode === 'preview' ? preview() : mode === 'save' ? save() : cancel();
```

## [03]-[ACCEPTED]

```ts
import { Match } from 'effect';

const run = Match.type<Mode>().pipe(Match.when('preview', preview), Match.when('save', save), Match.when('cancel', cancel), Match.exhaustive);
```
