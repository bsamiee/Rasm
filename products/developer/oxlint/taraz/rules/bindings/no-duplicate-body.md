# [NO_DUPLICATE_BODY]

`taraz/no-duplicate-body` reports sibling functions and private methods that repeat a computation under different local names.

## [01]-[REASON]

Keep the computation in one implementation. The rule follows local bindings by declaration and keeps property keys, literals, parameter defaults, and captures distinct. It compares parsed structure so a line break that changes a statement also changes the match.

## [02]-[REFUSED]

```ts
const unitPrice = (units: number) => units * pricePerUnit;
const itemCost = (count: number) => count * pricePerUnit;
```

## [03]-[ACCEPTED]

```ts
const itemCost = (units: number, pricePerUnit: number) => units * pricePerUnit;
```
