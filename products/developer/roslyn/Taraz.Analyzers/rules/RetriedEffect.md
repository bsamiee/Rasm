# [TRZ3123]

Effect or disposable inside a function that reruns on conflict or race, so keep the function pure or build the resource once.

The analysis follows overridden members and interface implementations and recognizes both synchronous and asynchronous resources.

## [01]-[REPORTS]

```csharp
cache.GetOrAdd(key, static key => new FileStream(key, FileMode.Open));
```

## [02]-[KEEPS]

```csharp
cache.GetOrAdd(key, static key => key.Length);
cache.GetOrAdd(key, static key => new Lazy<FileStream>(() => new FileStream(key, FileMode.Open)));
cache.GetOrAdd(key, static key => new Entry(key));

internal sealed class Entry {
    internal Entry(string key) {
        Key = key;
    }

    internal string Key { get; }
}
```
