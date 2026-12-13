# [MAX_PARAMS]

`taraz/max-params` bounds positional parameters.

## [01]-[REASON]

Positional arguments past a few lose their meaning at the call site. A private function taking that many takes values its caller already holds, so its steps belong in the caller. An exported operation takes its subject and one record of named options. Callbacks with inferred parameters, overriding and implementing methods, and signatures applied as type arguments follow their host and stay out of scope.

## [02]-[REFUSED]

```ts
const f = (a: A, b: B, c: C, d: D) => a;
export const render = (scene: Scene, width: number, height: number, samples: number) => draw(scene);
```

## [03]-[ACCEPTED]

```ts
export const render = (scene: Scene, options: { readonly width: number; readonly height: number; readonly samples: number }) => draw(scene);
host((a, b, c, d) => a);
```

## [04]-[OPTIONS]

One integer, the most positional parameters allowed, at least 1 and 3 by default:

```json
{ "rules": { "taraz/max-params": ["error", 4] } }
```
