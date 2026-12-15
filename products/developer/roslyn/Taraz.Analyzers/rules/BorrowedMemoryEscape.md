# [TRZ3024]

Memory and span views share storage with their owner. A `using` declaration or statement disposes that storage before a return completes.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `BorrowedMemoryEscape`           |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `BorrowedMemoryEscapeRule`       |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

```csharp
static Memory<byte> Read() {
    using IMemoryOwner<byte> rented = MemoryPool<byte>.Shared.Rent(4);
    return rented.Memory[..4];
}
```

## [03]-[REBUILT]

```csharp
static ReadOnlyMemory<byte> Read() {
    using IMemoryOwner<byte> rented = MemoryPool<byte>.Shared.Rent(4);
    return rented.Memory[..4].ToArray();
}
```

## [04]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` borrows memory from an owner disposed before the return completes, use it inside the lifetime or return an owned copy
```
