using System.Reflection;
using System.Reflection.Metadata;
using System.Reflection.PortableExecutable;
using System.Runtime.InteropServices;
using System.Runtime.Loader;

namespace Darbast;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal static class Program {
    private const string ArgumentsCode = "RUI0001";
    private const string ArgumentsMessage = "expects <project> <plug-in> <toolbar file> <references> as full paths";
    private const string UnloadableCode = "RUI0002";
    private const string UnloadableMessage = "fails to load with its references";
    private const string WriterKey = "RhinoToolbarWriter";
    private const string WriterMethod = "WriteDiagnostics";

    private sealed class PlugInContext(string[] references, bool collectible) : AssemblyLoadContext(nameof(PlugInContext), isCollectible: collectible) {
        private static readonly FrozenSet<string> s_shared =
            $"{AppContext.GetData("TRUSTED_PLATFORM_ASSEMBLIES")}".Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries)
                .Where(static path => !path.StartsWith(AppContext.BaseDirectory, StringComparison.OrdinalIgnoreCase))
                .Select(Path.GetFileNameWithoutExtension).OfType<string>().ToFrozenSet(StringComparer.OrdinalIgnoreCase);

        private readonly FrozenDictionary<string, string> _managed = references.Where(static path => path.EndsWith(".dll", StringComparison.OrdinalIgnoreCase))
            .DistinctBy(static path => Path.GetFileNameWithoutExtension(path), StringComparer.OrdinalIgnoreCase)
            .ToFrozenDictionary(static path => Path.GetFileNameWithoutExtension(path), StringComparer.OrdinalIgnoreCase);

        protected override Assembly? Load(AssemblyName assemblyName)
            => assemblyName.Name is { } name && !s_shared.Contains(name) && _managed.TryGetValue(name, out string? path) ? LoadFromAssemblyPath(path) : null;

        protected override nint LoadUnmanagedDll(string unmanagedDllName)
            => references.Where(path => string.Equals(Path.GetFileName(path), unmanagedDllName, StringComparison.OrdinalIgnoreCase)
                    || string.Equals(Path.GetFileNameWithoutExtension(path), unmanagedDllName, StringComparison.OrdinalIgnoreCase)
                    || string.Equals(Path.GetFileNameWithoutExtension(path), $"lib{unmanagedDllName}", StringComparison.OrdinalIgnoreCase))
                .Select(static path => NativeLibrary.TryLoad(path, out nint handle) ? handle : 0)
                .FirstOrDefault(static handle => handle != 0);
    }

    public static int Main(string[] args) => Run(args, Console.Error, collectible: false);

    internal static int Run(string[] args, TextWriter diagnostics, bool collectible = true) {
        string origin = args is [var project, _, _, _] ? project : AppDomain.CurrentDomain.FriendlyName;
        (string Code, string Message)[] errors = args is [_, var plugIn, var rui, var references] && args.All(static path => Path.IsPathFullyQualified(path))
            ? Generate(plugIn, rui, references, collectible)
            : [(ArgumentsCode, ArgumentsMessage)];
        diagnostics.Write(string.Concat(errors.Select(error => $"{origin} : error {error.Code} : {error.Message}{diagnostics.NewLine}")));
        return errors.Length is 0 ? 0 : 1;
    }

    private static (string Code, string Message)[] Generate(string plugIn, string rui, string references, bool collectible) {
        try {
            string[] paths = File.ReadAllLines(references);
            if (FindWriter(paths) is not { } writer) return [];
            PlugInContext context = new(paths, collectible);
            try {
                using AssemblyLoadContext.ContextualReflectionScope scope = context.EnterContextualReflection();
                Assembly assembly = context.LoadFromAssemblyPath(writer.AssemblyPath);
                return assembly.GetType(writer.TypeName, throwOnError: true)?.GetMethod(WriterMethod, BindingFlags.Public | BindingFlags.Static) switch {
                    MethodInfo run => run.CreateDelegate<Func<string, string, (string Code, string Message)[]>>()(plugIn, rui),
                    _ => [(UnloadableCode, $"{writer.TypeName}.{WriterMethod} {UnloadableMessage}")],
                };
            } finally {
                if (collectible) context.Unload();
            }
        } catch (Exception error) when (error is IOException or UnauthorizedAccessException or BadImageFormatException
            or TypeLoadException or TypeInitializationException or MissingMemberException) {
            return [(UnloadableCode, $"{Path.GetFileName(plugIn)} {UnloadableMessage}: {error.GetBaseException().Message.ReplaceLineEndings(": ")}")];
        }
    }

    private static (string AssemblyPath, string TypeName)? FindWriter(string[] references)
        => references
            .Where(static path => path.EndsWith(".dll", StringComparison.OrdinalIgnoreCase) && File.Exists(path))
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .Select(static path => (Path: path, TypeName: ReadWriterType(path)))
            .FirstOrDefault(static entry => entry.TypeName is not null) switch {
                (var path, { } typeName) => (path, typeName),
                _ => null,
            };

    private static string? ReadWriterType(string path) {
        try {
            using FileStream stream = File.OpenRead(path);
            using PEReader image = new(stream);
            if (!image.HasMetadata) return null;
            MetadataReader metadata = image.GetMetadataReader();
            foreach (CustomAttributeHandle handle in metadata.GetAssemblyDefinition().GetCustomAttributes()) {
                CustomAttribute attribute = metadata.GetCustomAttribute(handle);
                if (attribute.Constructor.Kind is not HandleKind.MemberReference) continue;
                EntityHandle parent = metadata.GetMemberReference((MemberReferenceHandle)attribute.Constructor).Parent;
                string? name = parent.Kind switch {
                    HandleKind.TypeReference => metadata.GetString(metadata.GetTypeReference((TypeReferenceHandle)parent).Name),
                    HandleKind.TypeDefinition => metadata.GetString(metadata.GetTypeDefinition((TypeDefinitionHandle)parent).Name),
                    _ => null,
                };
                if (!string.Equals(name, nameof(AssemblyMetadataAttribute), StringComparison.Ordinal)) continue;
                BlobReader reader = metadata.GetBlobReader(attribute.Value);
                if (reader.ReadUInt16() is 1 && string.Equals(reader.ReadSerializedString(), WriterKey, StringComparison.Ordinal))
                    return reader.ReadSerializedString();
            }

            return null;
        } catch (Exception error) when (error is BadImageFormatException or IOException or UnauthorizedAccessException) {
            return null;
        }
    }
}
