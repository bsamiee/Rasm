# [TRZ2054]

`Resolver.Initialize` registers the handler that loads RhinoCommon from an installed Rhino. The runtime compiles a whole method body before running it, so RhinoCommon members in a body that initializes the resolver fail to load wherever they appear. Calls to a method that always initializes the resolver count too. Initialize in a static constructor, or move RhinoCommon code to a method called afterwards.

Compilations that subscribe to `AssemblyLoadContext.Resolving` or `AppDomain.AssemblyResolve` go unreported, as their handler can load RhinoCommon first.

## [01]-[REPORTS]

```csharp
internal static class Program {
    private static void Main(string[] args) {
        Resolver.Initialize();
        using RhinoCore core = new(args);
    }
}
```

## [02]-[KEEPS]

```csharp
internal static class Program {
    static Program() => Resolver.Initialize();

    private static void Main(string[] args) {
        using RhinoCore core = new(args);
    }
}
```

```csharp
internal static class Program {
    private static void Main(string[] args) {
        Resolver.Initialize();
        Run(args);
    }

    private static void Run(string[] args) {
        using RhinoCore core = new(args);
    }
}
```
