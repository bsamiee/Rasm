# [TRZ3037]

Share a nonpublic method implementation when another method in the same type performs the same operations.

Matching follows local and parameter declarations through their uses in patterns, copies, and expressions. Overloads, selected members, conversions, constants, and evaluation order must agree. Calls to `MethodBase.GetCurrentMethod` read method identity.

```csharp
internal static class Tiles {
    private static int Row(int position, int stride) {
        var rounded = position + stride - 1;
        return rounded / stride;
    }

    private static int Band(int offset, int width) {
        var end = offset + width - 1;
        return end / width;
    }
}
```

Call one method for both results. Different public contracts can keep their entry points.
