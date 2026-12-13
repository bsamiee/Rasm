# [TRZ3024]

Memory and span views share storage with their owner. A `using` declaration or statement disposes that storage before a return completes.

## [01]-[VIEW]

```csharp
static Memory<byte> Read() {
    using IMemoryOwner<byte> rented = MemoryPool<byte>.Shared.Rent(4);
    return rented.Memory[..4];
}
```

## [02]-[COPY]

```csharp
static ReadOnlyMemory<byte> Read() {
    using IMemoryOwner<byte> rented = MemoryPool<byte>.Shared.Rent(4);
    return rented.Memory[..4].ToArray();
}
```
