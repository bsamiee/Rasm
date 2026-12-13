# [TRZ3027]

Use the integer type's parity predicate when the divisor is a literal two and the remainder only classifies a value as even or odd. A divisor such as `sizeof(char)` expresses alignment and stays intact.

```csharp
bool alternating = row % 2 != 0;
bool paired = count % 2 is 0;
```

```csharp
bool alternating = int.IsOddInteger(row);
bool paired = int.IsEvenInteger(count);
```

Signed remainder can be negative. `count % 2 == 1` on an unconstrained signed integer tests only one odd remainder. The rule preserves divisors derived from a format width, bitmask checks, remainders used as values, lifted arithmetic, and expression trees.
