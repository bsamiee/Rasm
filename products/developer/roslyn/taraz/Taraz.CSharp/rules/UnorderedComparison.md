# [TRZ3131]

NaN passes a relational refusal, test the accepted range.

Parsed and decoded values can be NaN, and every relational test of NaN is false. Values from any other origin are left alone.

## [01]-[REPORTS]

```csharp
internal static class Gains {
    internal static double Read(string text) {
        double gain = double.Parse(text, CultureInfo.InvariantCulture);
        if (gain < 0d || gain > 1d) throw new FormatException(text);
        return gain;
    }
}
```

## [02]-[KEEPS]

```csharp
internal static class Gains {
    internal static double Read(string text) {
        double gain = double.Parse(text, CultureInfo.InvariantCulture);
        return gain is >= 0d and <= 1d ? gain : throw new FormatException(text);
    }
}
```
