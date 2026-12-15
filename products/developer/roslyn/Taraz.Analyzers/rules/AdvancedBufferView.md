# [TRZ3025]

Writable buffer view used after advance.

## [01]-[REPORTS]

```csharp
internal static void Fill(IBufferWriter<byte> writer) {
    Span<byte> rows = writer.GetSpan(4);
    writer.Advance(4);
    rows[0] = 9;
}
```

## [02]-[KEEPS]

```csharp
internal static void Fill(IBufferWriter<byte> writer) {
    Span<byte> rows = writer.GetSpan(4);
    writer.Advance(4);
    rows = writer.GetSpan(1);
    rows[0] = 9;
}
```
