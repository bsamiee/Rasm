using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Reflection.Metadata;
using System.Reflection.PortableExecutable;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using System.Threading;
using Darbast.Sdk;

namespace RhinoEntry;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class Body<THost> {
    private object? _callbacks;
    private object? _gate;

    internal ref readonly TResult Get<TResult>(THost instance, Func<THost, TResult> attach) where TResult : struct
        => ref ((StrongBox<TResult>)(Volatile.Read(ref _callbacks) ?? Initialize(instance, attach))).Value;

    private object Initialize<TResult>(THost instance, Func<THost, TResult> attach) where TResult : struct
        => LazyInitializer.EnsureInitialized(ref _callbacks, ref _gate, () => new StrongBox<TResult>(attach(instance)));
}

internal sealed class Body(string path, AssemblyLoadContext host, Dictionary<string, AssemblyLoadContext> shared) : AssemblyLoadContext(Path.GetFileNameWithoutExtension(path)) {
    private static readonly Lazy<Assembly> s_body = new(Open);

    private readonly AssemblyDependencyResolver _resolver = new(path);
    private readonly string _directory = Path.GetDirectoryName(path)!;

    internal static TResult Invoke<THost, TResult>(THost instance, Func<THost, TResult> entry) {
        Type type = s_body.Value.GetType(entry.Method.DeclaringType!.FullName!, throwOnError: true)!;
        MethodInfo method = type.GetMethod(entry.Method.Name) ?? throw new MissingMethodException(type.FullName, entry.Method.Name);
        return method.CreateDelegate<Func<THost, TResult>>()(instance);
    }

    private static Assembly Open() {
        Assembly shell = typeof(Body).Assembly;
        string path = Path.ChangeExtension(shell.Location, ".dll");
        AssemblyLoadContext host = GetLoadContext(shell) ?? Default;
        Dictionary<string, AssemblyLoadContext> shared = shell.GetExportedTypes().Select(static type => type.BaseType!.Assembly)
            .Append(typeof(Rhino.PlugIns.PlugIn).Assembly).Append(typeof(object).Assembly).Distinct()
            .SelectMany(static assembly => assembly.GetReferencedAssemblies().Prepend(assembly.GetName()))
            .Select(static reference => reference.Name!).Distinct(StringComparer.OrdinalIgnoreCase).ToDictionary(static name => name, _ => host, StringComparer.OrdinalIgnoreCase);
        Body context = new(path, host, shared);
        if (OperatingSystem.IsMacOS()) context.ShareRegistrations();
        return context.LoadFromAssemblyPath(path);
    }

    protected override Assembly? Load(AssemblyName assemblyName) {
        if (assemblyName.Name is not { } name) return null;
        if (shared.TryGetValue(name, out AssemblyLoadContext? owner)) return owner.LoadFromAssemblyName(assemblyName);
        string file = _resolver.ResolveAssemblyToPath(assemblyName) ?? Path.Join(_directory, assemblyName.CultureName, name + ".dll");
        if (File.Exists(file)) return LoadFromAssemblyPath(file);
        if (assemblyName.CultureName is { Length: > 0 } || name.EndsWith(".resources", StringComparison.OrdinalIgnoreCase)
            || name.EndsWith(".XmlSerializers", StringComparison.OrdinalIgnoreCase)) return null;
        try {
            return host.LoadFromAssemblyName(assemblyName);
        } catch (Exception error) when (error is FileNotFoundException or FileLoadException) {
            throw new FileNotFoundException($"{Name} resolves {assemblyName.FullName} neither beside its body in {_directory} nor through {host.Name}", name, error);
        }
    }

    protected override nint LoadUnmanagedDll(string unmanagedDllName) {
        if (Path.IsPathRooted(unmanagedDllName)) return 0;
        if (_resolver.ResolveUnmanagedDllToPath(unmanagedDllName) is { } resolved) return LoadUnmanagedDllFromPath(resolved);
        if (!unmanagedDllName.Equals(Path.GetFileName(unmanagedDllName), StringComparison.Ordinal)) return 0;
        (string platform, string prefix, string extension) = OperatingSystem.IsMacOS() ? ("osx", "lib", ".dylib")
            : OperatingSystem.IsWindows() ? ("win", "", ".dll") : ("linux", "lib", ".so");
        string runtime = RuntimeInformation.RuntimeIdentifier;
        string portable = runtime.LastIndexOf('-') is >= 0 and var separator ? platform + runtime[separator..] : platform;
        string[] stems = unmanagedDllName.StartsWith(prefix, StringComparison.Ordinal) ? [unmanagedDllName] : [unmanagedDllName, prefix + unmanagedDllName];
        var directories = new[] { runtime, portable, platform }.Distinct(StringComparer.Ordinal)
            .Select(rid => Path.Join(_directory, "runtimes", rid, "native")).Append(_directory);
        var files = from directory in directories
                    from stem in stems
                    from name in stem.EndsWith(extension, StringComparison.OrdinalIgnoreCase) ? new[] { stem } : new[] { stem, stem + extension }
                    select Path.Join(directory, name);
        return files.FirstOrDefault(File.Exists) is { } file ? LoadUnmanagedDllFromPath(file) : 0;
    }

    private void ShareRegistrations() {
        Dictionary<string, (Guid Id, string[] References)> graph = new(shared.Comparer);
        HashSet<string> registrations = new(graph.Comparer);
        foreach (string file in Directory.EnumerateFiles(_directory, "*.dll")) {
            if (graph.Comparer.Equals(Path.GetFileNameWithoutExtension(file), Name)) continue;
            using PEReader image = new(File.OpenRead(file));
            MetadataReader metadata;
            try {
                if (!image.HasMetadata || !(metadata = image.GetMetadataReader()).IsAssembly) continue;
            } catch (BadImageFormatException) {
                continue;
            }
            string name = metadata.GetString(metadata.GetAssemblyDefinition().Name);
            if (shared.ContainsKey(name)) continue;
            graph[name] = (metadata.GetGuid(metadata.GetModuleDefinition().Mvid),
                [.. metadata.AssemblyReferences.Select(handle => metadata.GetString(metadata.GetAssemblyReference(handle).Name))]);
            if (metadata.AssemblyValues("ObjectiveCClasses").Any(static value => bool.TryParse(value, out bool registered) && registered)) registrations.Add(name);
        }
        if (registrations.Count is 0) return;

        SortedSet<string> Closure(string root) {
            SortedSet<string> names = new(StringComparer.OrdinalIgnoreCase);
            Stack<string> pending = new([root]);
            while (pending.TryPop(out string? name)) {
                if (!graph.TryGetValue(name, out var module) || !names.Add(name)) continue;
                foreach (string reference in module.References) pending.Push(reference);
            }
            return names;
        }

        var roots = registrations.ToDictionary(static name => name, Closure, graph.Comparer);
        var bindings = roots.Values.SelectMany(static names => names).Distinct(graph.Comparer).Select(name => {
            SortedSet<string>? registered = roots.GetValueOrDefault(name);
            Guid[] modules = [.. (registered ?? Closure(name)).Select(dependency => graph[dependency].Id)];
            string key = registered is null ? $"{graph[name].Id}:{string.Join(':', modules)}" : name;
            return (Name: name, Key: key, Modules: modules);
        }).ToArray();
        lock (Default) {
            AppDomain domain = AppDomain.CurrentDomain;
            foreach (var (name, key, modules) in bindings) {
                AssemblyLoadContext owner = domain.GetData(key) switch {
                    (Guid[] prior, AssemblyLoadContext held) => prior.SequenceEqual(modules) ? held
                        : throw new FileLoadException($"{Name} and {held.Name} require incompatible Objective-C dependencies for {name}. Install matching plug-in builds."),
                    _ => roots.Where(root => root.Value.Contains(name)).Select(root => domain.GetData(root.Key))
                        .OfType<(Guid[] Modules, AssemblyLoadContext Owner)>().Select(static entry => entry.Owner).Distinct().ToArray() switch {
                            [] => this,
                            [var existing] => existing,
                            _ => throw new FileLoadException($"{Name} cannot bind {name} to multiple Objective-C dependency owners."),
                        },
                };
                if (owner != this) shared.Add(name, owner);
            }
            foreach (var (name, key, modules) in bindings)
                domain.SetData(key, (modules, shared.GetValueOrDefault(name, this)));
        }
    }
}
