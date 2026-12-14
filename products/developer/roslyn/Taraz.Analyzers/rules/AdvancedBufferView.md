# [TRZ3025]

`IBufferWriter<T>.Advance` commits a write. Complete writes through a span or memory view before advancing. Obtain a new view for the next write. [BCL contract](https://learn.microsoft.com/en-us/dotnet/api/system.buffers.ibufferwriter-1.advance)

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `AdvancedBufferView`             |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `AdvancedBufferViewRule`         |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[COMMIT_BEFORE_WRITE]

```csharp
static void Write(IBufferWriter<byte> writer, ReadOnlySpan<byte> bytes) {
    Span<byte> target = writer.GetSpan(bytes.Length);
    writer.Advance(bytes.Length);
    bytes.CopyTo(target);
}
```

## [03]-[COPY_AND_COMMIT]

```csharp
static void Write(IBufferWriter<byte> writer, ReadOnlySpan<byte> bytes) => writer.Write(bytes);
```

## [04]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` still points to a view acquired before `Advance`, finish writing before advancing or obtain a fresh view
```
