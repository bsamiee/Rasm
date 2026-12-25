# [NO_SECOND_EXPORT]

`taraz/no-second-export` reports each name a module exports beside its concept.

## [01]-[REASON]

A module states one concept, and its reader imports one name for it. A second value is either part of the first or a concept that wants a module of its own.

A type the concept is built on may stand beside it, such as an option it takes or a class it returns, and so may a type derived from it. Callers have to name it, and so does TypeScript in the declarations of modules that infer from it. The rule follows the names the exported value reads, through other declarations of the module.

One name can serve a value and a type. A module with a default export is read by a host, which can ask for further names beside it, as Nx does for `afterAllProjectsVersioned`. Such a module passes.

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
