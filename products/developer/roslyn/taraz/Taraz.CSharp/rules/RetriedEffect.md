# [TRZ3123]

Effect or disposable inside a function that reruns on conflict or race, so keep the function pure or build the resource once.

Interface calls count when every implementation in the project has an effect. Guards and asserts that only throw (`ArgumentNullException.ThrowIfNull`, `Debug.Assert`) count as none. Filling a cache through `??=`, `TryAdd`, `GetOrAdd`, or `LazyInitializer.EnsureInitialized` repeats safely and counts as none, and a disposable built to fill it still counts. Constructors filling a collection their own field initializer creates change only the new instance, while a field set from an argument stays shared.

## [01]-[REPORTS]

```csharp
cache.GetOrAdd(key, static key => new FileStream(key, FileMode.Open));
```

## [02]-[KEEPS]

```csharp
cache.GetOrAdd(key, static key => key.Length);
cache.GetOrAdd(key, _ => label ??= name.Trim());
cache.GetOrAdd(key, static key => new Lazy<FileStream>(() => new FileStream(key, FileMode.Open)));
cache.GetOrAdd(key, static key => new Entry(key));

internal sealed class Entry {
    private readonly Dictionary<string, int> _counts = [];

    internal Entry(string key) {
        Key = key;
        _counts[key] = key.Length;
    }

    internal string Key { get; }
}
```
