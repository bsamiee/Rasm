# [TRZ3104]

Callback value passed out through a captured write, so return it in the result.

## [01]-[REPORTS]

```csharp
int total = 0;
items.Iter(item => total += item.Count);
return total;
```

## [02]-[KEEPS]

```csharp
items.Iter(item => {
    int total = item.Count;
    log.Write(total);
});
```
