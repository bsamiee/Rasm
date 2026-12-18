# [TRZ3133]

Folded range test throws in a checked context, test both bounds.

Compilations set the overflow context through `CheckForOverflowUnderflow`, and `checked` or `unchecked` overrides it. Nonnegative values and tested lower bounds are left alone.

## [01]-[REPORTS]

```csharp
internal static bool Holds(int[] items, int index) => checked((uint)index < (uint)items.Length);
internal static bool Digit(uint code) => checked(code - 48u <= 9u);
```

## [02]-[KEEPS]

```csharp
internal static bool Holds(int[] items, int index) => index >= 0 && index < items.Length;
internal static bool Digit(uint code) => unchecked(code - 48u <= 9u);
```
