using System.Globalization;
using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.PlugIns.HostViews;

[assembly: InternalsVisibleTo(nameof(HostTypes))]

namespace Rasm.RhinoCommon.PlugIns.HostViews;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostTypes {
    private static readonly AtomHashMap<(Type Host, Guid Id), Lazy<Type>> s_identified = AtomHashMap<(Type Host, Guid Id), Lazy<Type>>();

    public static Type Identified<THost>(Guid id, string name, params Seq<object> bound) where THost : class
        => Created<THost>(name, new CustomAttributeBuilder(typeof(GuidAttribute).GetConstructor([typeof(string)])!, [id.ToString("D", CultureInfo.InvariantCulture)]), bound, id);

    public static Type Derived<THost>(string name, CustomAttributeBuilder attribute, params Seq<object> bound) where THost : class
        => Created<THost>(name, attribute, bound, None);

    private static Type Created<THost>(string name, CustomAttributeBuilder attribute, Seq<object> bound, Option<Guid> id) where THost : class {
        (ConstructorInfo constructor, Seq<ParameterInfo> parameters) = typeof(THost).GetConstructors(BindingFlags.Instance | BindingFlags.NonPublic)
            .Select(static constructor => (Constructor: constructor, Parameters: toSeq(constructor.GetParameters())))
            .First(candidate => candidate.Parameters.Count >= bound.Count && candidate.Parameters.Zip(bound).ForAll(static pair => pair.First.ParameterType.IsInstanceOfType(pair.Second)));
        Type host = id.Match(Some: key => s_identified.FindOrAdd((typeof(THost), key), () => new Lazy<Type>(Build)).Value, None: Build);
        return parameters.Zip(bound).Iter(held => host.GetField(held.First.Name!)!.SetValue(obj: null, held.Second)).Return(host);

        Type Build() {
            TypeBuilder type = AssemblyBuilder.DefineDynamicAssembly(new AssemblyName(nameof(HostTypes)), AssemblyBuilderAccess.Run)
                .DefineDynamicModule(nameof(HostTypes))
                .DefineType(name, TypeAttributes.Public | TypeAttributes.Sealed, typeof(THost));
            type.SetCustomAttribute(attribute);
            Type[] taken = [.. parameters.Skip(bound.Count).Map(static parameter => parameter.ParameterType)];
            ILGenerator built = type.DefineConstructor(MethodAttributes.Public, CallingConventions.HasThis, taken).GetILGenerator();
            built.Emit(OpCodes.Ldarg_0);
            parameters.Take(bound.Count).Iter(parameter =>
                built.Emit(OpCodes.Ldsfld, type.DefineField(parameter.Name!, parameter.ParameterType, FieldAttributes.Public | FieldAttributes.Static)));
            toSeq(Enumerable.Range(1, taken.Length)).Iter(position => built.Emit(OpCodes.Ldarg, (short)position));
            built.Emit(OpCodes.Call, constructor);
            built.Emit(OpCodes.Ret);
            return type.CreateType();
        }
    }
}
