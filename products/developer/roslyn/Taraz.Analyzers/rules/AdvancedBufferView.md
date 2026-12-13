# [TRZ3025]

`IBufferWriter<T>.Advance` commits a write. Complete writes through a span or memory view before advancing. Obtain a new view for the next write. [BCL contract](https://learn.microsoft.com/en-us/dotnet/api/system.buffers.ibufferwriter-1.advance)

## [01]-[COMMIT_BEFORE_WRITE]

```csharp
static void Write(IBufferWriter<byte> writer, ReadOnlySpan<byte> bytes) {
    Span<byte> target = writer.GetSpan(bytes.Length);
    writer.Advance(bytes.Length);
    bytes.CopyTo(target);
}
```

## [02]-[COPY_AND_COMMIT]

```csharp
static void Write(IBufferWriter<byte> writer, ReadOnlySpan<byte> bytes) => writer.Write(bytes);
```
