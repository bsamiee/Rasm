# [NO_DUPLICATE_BODY]

`taraz/no-duplicate-body` reports sibling functions and private methods that repeat a computation under different local names.

## [01]-[REASON]

Keep the computation in one implementation. Matching follows local bindings by declaration and keeps property keys, literals, parameter defaults, and captures distinct. Comparisons inspect parsed structure. Line breaks that change statement boundaries change the match.

## [02]-[REFUSED]

```ts
const unitPrice = (units: number) => units * pricePerUnit;
const itemCost = (count: number) => count * pricePerUnit;
```

## [03]-[ACCEPTED]

```ts
const itemCost = (units: number, pricePerUnit: number) => units * pricePerUnit;
```
