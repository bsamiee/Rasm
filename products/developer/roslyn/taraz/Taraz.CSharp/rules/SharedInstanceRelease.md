# [TRZ3143]

Some members hand every caller the same instance, so one reader's `using`, `use` or `Dispose` ends it for every other reader. Members with a `SharedInstance` row in an additional file named `MemberRoles.txt` or `MemberRoles.<name>.txt` return such an instance, a row naming a type covers each of its members returning a disposable, and a value lifted, awaited or returned from it stays shared. Release resources you own. When a variable can hold a shared or owned resource, separate their lifetimes.

Its fix removes the release when every resource reaching it is shared and the acquisition stays in place.

## [01]-[REPORTS]

```csharp
using NSNumber flag = NSNumber.FromBoolean(true);
```

```csharp
IO<IMTLCommandBuffer> Root(MPSCommandBuffer buffer) => use(() => buffer.RootCommandBuffer);
```

## [02]-[KEEPS]

```csharp
NSNumber flag = NSNumber.FromBoolean(true);
```

```csharp
IO<IMTLCommandBuffer> Root(MPSCommandBuffer buffer) => IO.lift(() => buffer.RootCommandBuffer);
```
