# [TRZ3024]

Borrowed memory escapes its owner.

The return must trace back to at least one owner, and every possible owner must reach a resource released by this scope. An unresolved origin supplies no evidence.

## [01]-[REPORTS]

```csharp
internal static Memory<byte> Rented() {
    using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
    return owner.Memory[..4];
}
```

## [02]-[KEEPS]

```csharp
internal static ReadOnlyMemory<byte> Copied() {
    using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
    return owner.Memory.ToArray();
}

internal static Memory<byte> Lent(IMemoryOwner<byte> owner) => owner.Memory;
```
