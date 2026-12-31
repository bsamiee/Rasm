# [NO_SECOND_EXPORT]

`taraz/no-second-export` reports each name a module exports beside its concept.

## [01]-[REASON]

Modules state one concept, and readers import one name for it. Additional values belong inside the main export or in separate modules.

Types that the concept builds on (options it takes, classes it returns) and types derived from it can stand beside it. Callers and TypeScript must name those types in declarations of modules that infer from the concept. Analysis follows names read by the exported value through other declarations in the module.

One name can serve a value and a type. Hosts loading a default export can request additional named exports beside it (as Nx does for `afterAllProjectsVersioned`). Modules with a default export pass.

## [02]-[REFUSED]

```ts
type Locale = { readonly tag: string };
const measure = (text: string): number => text.length;
const split = (text: string): readonly string[] => text.split(' ');

export { type Locale, measure, split };
```

## [03]-[ACCEPTED]

```ts
type Options = { readonly by: 'word' | 'grapheme' };
const measure = (text: string, options: Options): number => segment(text, options).length;

export { measure, type Options };
```
