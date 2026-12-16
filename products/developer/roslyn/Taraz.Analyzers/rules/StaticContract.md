# [TRZS1033]

Suppresses CA1033 on a static abstract interface member implemented explicitly.

## [01]-[SUPPRESSES]

```csharp
public abstract class Effect<TSelf> : IDeclared<TSelf> where TSelf : Effect<TSelf> {
    static Fin<Definition> IDeclared<TSelf>.Definition => Declared<TSelf>();
}
```

## [02]-[KEEPS]

```csharp
public class Effect : IDisposable {
    void IDisposable.Dispose() { }
}
```
