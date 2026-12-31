# [TNETS0003]

Suppresses `CA1033` on a static abstract interface member implemented explicitly.

Methods, properties and events can implement static abstract interface members explicitly. Analysis considers every explicit contract on the member.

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
