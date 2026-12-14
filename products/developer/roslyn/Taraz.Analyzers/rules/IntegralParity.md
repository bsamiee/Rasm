# [TRZ3027]

Use the integer type's parity predicate when the literal divisor `2` classifies a value as even or odd. Divisors such as `sizeof(char)` express alignment and stay intact.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `IntegralParity`                 |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `IntegralParityRule`             |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

```csharp
bool alternating = row % 2 != 0;
bool paired = count % 2 is 0;
```

```csharp
bool alternating = int.IsOddInteger(row);
bool paired = int.IsEvenInteger(count);
```

Signed remainder can be negative. `count % 2 == 1` on an unconstrained signed integer tests only one odd remainder. The rule preserves divisors derived from a format width, bitmask checks, remainders used as values, lifted arithmetic, and expression trees.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` tests integral parity, write `{1}.{2}({3})`
```
