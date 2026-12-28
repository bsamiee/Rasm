using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Reflection.Metadata;
using System.Reflection.PortableExecutable;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using System.Threading;

namespace RhinoEntry;

// --- [LOADING] -------------------------------------------------------------------------

internal sealed class Body<THost> {
    private object? _callbacks;
    private object? _gate;

    internal TResult Get<TResult>(THost instance, Func<THost, TResult> attach) where TResult : struct
        => _callbacks is TResult ready ? ready : (TResult)LazyInitializer.EnsureInitialized(ref _callbacks, ref _gate, () => (object)attach(instance));
}

internal sealed class Body(string path, AssemblyLoadContext host, HashSet<string> shared) : AssemblyLoadContext(Path.GetFileNameWithoutExtension(path)) {
    private readonly AssemblyDependencyResolver _resolver = new(path);
    private readonly string _directory = Path.GetDirectoryName(path)!;
    private readonly HashSet<string> _objectiveC = new(StringComparer.OrdinalIgnoreCase);
    private AssemblyLoadContext? _owner;

    private static readonly Lazy<Assembly> s_body = new(Open);

    internal static TResult Invoke<THost, TResult>(THost instance, Func<THost, TResult> entry) {
        Type type = s_body.Value.GetType(entry.Method.DeclaringType!.FullName!, throwOnError: true)!;
        MethodInfo method = type.GetMethod(entry.Method.Name) ?? throw new MissingMethodException(type.FullName, entry.Method.Name);
        return method.CreateDelegate<Func<THost, TResult>>()(instance);
    }

    private static Assembly Open() {
        Assembly shell = typeof(Body).Assembly;
        string file = shell.GetCustomAttributes<AssemblyMetadataAttribute>().Single(attribute => attribute.Key == nameof(Body)).Value!;
        string path = Path.GetFullPath(file, Path.GetDirectoryName(shell.Location)!);
        HashSet<string> shared = new(StringComparer.OrdinalIgnoreCase);
        foreach (Assembly assembly in shell.GetExportedTypes().Select(type => type.BaseType!.Assembly).Append(typeof(Rhino.PlugIns.PlugIn).Assembly).Append(typeof(object).Assembly).Distinct()) {
            shared.Add(assembly.GetName().Name!);
            foreach (AssemblyName reference in assembly.GetReferencedAssemblies()) shared.Add(reference.Name!);
        }
        Body context = new(path, GetLoadContext(shell) ?? Default, shared);
        if (OperatingSystem.IsMacOS()) context.ShareRegistrations();
        return context.LoadFromAssemblyPath(path);
    }

    protected override Assembly? Load(AssemblyName assemblyName) {
        if (assemblyName.Name is not { } name) return null;
        if (shared.Contains(name)) return host.LoadFromAssemblyName(assemblyName);
        if (_owner != null && _owner != this && _objectiveC.Contains(name)) return _owner.LoadFromAssemblyName(assemblyName);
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
        if (_resolver.ResolveUnmanagedDllToPath(unmanagedDllName) is { } resolved) return LoadUnmanagedDllFromPath(resolved);
        if (Path.IsPathRooted(unmanagedDllName)) return File.Exists(unmanagedDllName) ? LoadUnmanagedDllFromPath(unmanagedDllName) : 0;
        if (Path.GetFileName(unmanagedDllName) != unmanagedDllName) return 0;
        string platform = OperatingSystem.IsMacOS() ? "osx" : OperatingSystem.IsWindows() ? "win" : "linux";
        string extension = platform switch { "osx" => ".dylib", "win" => ".dll", _ => ".so" };
        string[] stems = platform == "win" || unmanagedDllName.StartsWith("lib", StringComparison.Ordinal) ? [unmanagedDllName] : [unmanagedDllName, "lib" + unmanagedDllName];
        string[] systems = [RuntimeInformation.RuntimeIdentifier, $"{platform}-{RuntimeInformation.ProcessArchitecture.ToString().ToLowerInvariant()}", platform];
        var directories = systems.Distinct().Select(system => Path.Join(_directory, "runtimes", system, "native")).Append(_directory);
        var files = from directory in directories
                    from stem in stems
                    from name in new[] { stem, stem + extension }
                    select Path.Join(directory, name);
        return files.FirstOrDefault(File.Exists) is { } file ? LoadUnmanagedDllFromPath(file) : 0;
    }

    // --- [OBJECTIVE_C]

    private void ShareRegistrations() {
        Dictionary<string, (Guid Id, string[] References)> graph = new(StringComparer.OrdinalIgnoreCase);
        List<string> registrations = [];
        foreach (string file in Directory.EnumerateFiles(_directory, "*.dll")) {
            using PEReader image = new(File.OpenRead(file));
            if (!image.HasMetadata) continue;
            MetadataReader metadata = image.GetMetadataReader();
            AssemblyDefinition assembly = metadata.GetAssemblyDefinition();
            string name = metadata.GetString(assembly.Name);
            if (shared.Contains(name)) continue;
            graph[name] = (metadata.GetGuid(metadata.GetModuleDefinition().Mvid),
                [.. metadata.AssemblyReferences.Select(handle => metadata.GetString(metadata.GetAssemblyReference(handle).Name))]);
            foreach (CustomAttributeHandle handle in assembly.GetCustomAttributes()) {
                CustomAttribute attribute = metadata.GetCustomAttribute(handle);
                if (attribute.Constructor.Kind != HandleKind.MemberReference) continue;
                EntityHandle parent = metadata.GetMemberReference((MemberReferenceHandle)attribute.Constructor).Parent;
                if (parent.Kind != HandleKind.TypeReference || !metadata.StringComparer.Equals(metadata.GetTypeReference((TypeReferenceHandle)parent).Name, nameof(AssemblyMetadataAttribute))) continue;
                BlobReader reader = metadata.GetBlobReader(attribute.Value);
                if (reader.ReadUInt16() == 1 && reader.ReadSerializedString() == "ObjectiveCClasses" && bool.TryParse(reader.ReadSerializedString(), out bool registered) && registered)
                    registrations.Add(name);
            }
        }
        if (registrations.Count == 0) return;
        Stack<string> pending = new(registrations);
        while (pending.TryPop(out string? name)) {
            if (!graph.TryGetValue(name, out var module) || !_objectiveC.Add(name)) continue;
            foreach (string reference in module.References) pending.Push(reference);
        }
        Guid[] modules = [.. _objectiveC.Order(StringComparer.OrdinalIgnoreCase).Select(name => graph[name].Id)];
        AppDomain domain = AppDomain.CurrentDomain;
        lock (domain) {
            _owner = registrations.Select(domain.GetData).OfType<(Guid[] Modules, AssemblyLoadContext Owner)>()
                .Select(entry => entry.Modules.SequenceEqual(modules) ? entry.Owner
                    : throw new FileLoadException($"{Name} and {entry.Owner.Name} require incompatible Objective-C dependencies. Install matching plug-in builds."))
                .Distinct().SingleOrDefault() ?? this;
            foreach (string name in registrations) domain.SetData(name, (modules, _owner));
        }
    }
}
