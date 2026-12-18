# [TRZ1027]

Chains that wrap every earlier step again cost quadratic time or overflow the call stack, so run steps in order under one `EnvIO` or one `Trampoline`.

Traversals count when their result is a computation under `IO`. Recursive `Trampoline` members count when their last step yields a pure value.

## [01]-[REPORTS]

```csharp
static IO<Seq<int>> Sizes(Seq<string> names, Func<string, IO<int>> size) => names.TraverseM(size).As();
static Trampoline<int> Sum(int count) => count is 0 ? Trampoline.Pure(0) : Trampoline.More(() => Sum(count - 1)).Map(total => total + count);
```

## [02]-[KEEPS]

```csharp
static IO<Seq<int>> Sizes(Seq<string> names, Func<string, IO<int>> size) => names.Traverse(size).As();
static Trampoline<int> Sum(int count) => count is 0
    ? Trampoline.Pure(0)
    : Trampoline.More(() => Sum(count - 1)).Bind(total => Trampoline.More(() => Trampoline.Pure(total + count)));
```
