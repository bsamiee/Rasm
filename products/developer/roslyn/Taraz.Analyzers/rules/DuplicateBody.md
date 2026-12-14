# [TRZ3037]

Share a nonpublic method implementation when another method in the same type performs the same operations.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                     |
| :-----: | :------- | :-------------------------- |
|  [01]   | Name     | `DuplicateBody`             |
|  [02]   | Category | `Code.CSharp`               |
|  [03]   | Severity | Error                       |
|  [04]   | Analyzer | `DuplicateBodyRule`         |
|  [05]   | Code fix | None                        |
|  [06]   | Reported | At the end of a compilation |

## [02]-[REFUSES]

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

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` repeats the implementation of `{1}`, share the implementation
```
