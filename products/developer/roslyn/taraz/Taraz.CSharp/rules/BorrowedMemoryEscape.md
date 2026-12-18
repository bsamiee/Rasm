# [TRZ3024]

Borrowed memory or disposed resource used outside its scope.

Scopes are `using` blocks, `using` declarations, and `try` blocks that dispose in `finally`. Values report when every possible origin reads a resource its scope disposes, and unresolved origins supply no evidence.

## [01]-[REPORTS]

```csharp
internal static Memory<byte> Rented() {
    using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
    return owner.Memory[..4];
}

internal static int Length(string path) {
    Stream held;
    using (Stream source = File.OpenRead(path)) held = source;
    return (int)held.Length;
}

internal static Func<int> Deferred(string path) {
    using Stream source = File.OpenRead(path);
    return () => source.ReadByte();
}
```

## [02]-[KEEPS]

```csharp
internal static ReadOnlyMemory<byte> Copied() {
    using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
    return owner.Memory.ToArray();
}

internal static Memory<byte> Lent(IMemoryOwner<byte> owner) => owner.Memory;

internal static Memory<byte> Other(bool first, IMemoryOwner<byte> left, IMemoryOwner<byte> right) {
    using (first ? left : right) return first ? right.Memory : left.Memory;
}
```
