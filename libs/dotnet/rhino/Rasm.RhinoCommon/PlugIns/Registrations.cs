using System.Collections.Generic;
using System.Reflection;
using System.Runtime.CompilerServices;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Engines;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.ObjectManager;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.Render.CustomRenderMeshes;
using Rhino.Render.PostEffects;
using Rhino.Render.UICommands;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Registration(Type Base, Func<PlugIn, Assembly, IO<Unit>> Register);

internal sealed class ScannedAssembly(Assembly assembly) : Assembly {
    private readonly Type[] _types = [.. Registrations.Types(assembly)];

    public override string? FullName => assembly.FullName;

    public override Type[] GetExportedTypes() => _types;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Registrations {

    // --- [TYPES]

    public static Seq<Type> Types(Assembly plugIn)
        => toSeq(Try.lift<Type?[]>(plugIn.GetTypes).Run()
                .BindFail(static error => error.Exception
                    .Bind(static held => held switch { ReflectionTypeLoadException partial => Some(partial.Types), _ => Option<Type?[]>.None })
                    .ToFin(error))
                .ThrowIfFail())
            .Choose(Optional);

    // --- [ROWS]

    internal static Seq<Registration> All { get; } = [
        new(typeof(RenderContent), static (plugIn, scanned) => IO.lift(() => RenderContent.RegisterContent(scanned, plugIn.Id)).Map(static _ => unit)),
        new(typeof(PostEffect), static (plugIn, scanned) => Each(scanned, typeof(StackEffect<>), static type => IO.lift(() =>
                Optional(typeof(StackEffect<>).MakeGenericType(type).GetProperty(nameof(StackEffect<>.Declared), BindingFlags.NonPublic | BindingFlags.Static))
                    .ToFin(Fault.Of(RhinoReason.Missing, type))
                    .Bind(declared => Conversions.Cast<Fin<EffectDefinition<EffectChain>>>(declared.GetValue(obj: null), type))
                    .Bind(static declared => declared)
                    .Map(static _ => unit)))
            >> IO.lift(() => PostEffect.RegisterPostEffect(scanned, plugIn.Id)).Map(static _ => unit)),
        new(typeof(RenderMeshProvider), static (plugIn, scanned) => IO.lift(() => RenderMeshProvider.RegisterProviders(scanned, plugIn))),
        new(typeof(RealtimeEngine<>), static (_, scanned) => Each(scanned, typeof(RealtimeEngine<>), static type => IO.lift(() =>
            Optional(typeof(RealtimeEngine<>).MakeGenericType(type).GetMethod(nameof(RealtimeEngine<>.Register), Type.EmptyTypes))
                .ToFin(Fault.Of(RhinoReason.Missing, type))
                .Bind(register => Conversions.Cast<IO<Unit>>(register.Invoke(obj: null, parameters: null), type)))
            .Bind(static register => register))),
        new(typeof(LightManagerSupport), static (plugIn, scanned) => IO.lift(() => LightManagerSupport.RegisterProviders(scanned, plugIn.Id))),
        new(typeof(UICommand), static (plugIn, scanned) => IO.lift(() => UICommand.RegisterRdkUICommand(scanned, plugIn.Id)).Map(static _ => unit)),
        new(typeof(VisualAnalysisMode), static (_, scanned) => Each(scanned, typeof(VisualAnalysisMode), static type => Products.Of(() => VisualAnalysisMode.Register(type)).Map(static _ => unit))),
        new(typeof(ObjectManagerExtension), static (_, scanned) => Each(scanned, typeof(ObjectManagerExtension), static type =>
            IO.lift(() => Conversions.Cast<ObjectManagerExtension>(Activator.CreateInstance(type), type)).Bind(static extension => IO.lift(() => ObjectManager.RegisterExtension(extension))))),
        new(typeof(UserData), static (_, scanned) => Each(scanned, typeof(UserData), static type =>
            IO.lift(() => RegisterNative(owner: null, Conversions.Unset(Optional(type.FullName)), type.GUID, Optional(type.GetCustomAttribute<ClassIdAttribute>()).Map(static declared => declared.Id).IfNone(type.GUID)))
            >> IO.lift(() => RegisterType(owner: null, type)))),
        .. toSeq([typeof(CustomCurveObject), typeof(CustomMeshObject), typeof(CustomBrepObject), typeof(CustomPointObject)]).Map(static root => new Registration(root, (_, scanned) => Each(scanned, root, static type =>
            use(IO.lift(() => Conversions.Cast<RhinoObject>(Activator.CreateInstance(type), type))).Map(static _ => unit).Bracket()))),
    ];

    internal static IO<Unit> Register(PlugIn plugIn, Assembly body)
        => IO.lift(() => new ScannedAssembly(body))
            .Bind(scanned => Products.Each(All.Filter(row => Concrete(scanned, row.Base).Any()).Map(row => row.Register(plugIn, scanned))))
            .Map(static _ => unit);

    private static IO<Unit> Each(Assembly scanned, Type root, Func<Type, IO<Unit>> register)
        => Products.Each(toSeq(Concrete(scanned, root)).Map(register)).Map(static _ => unit);

    private static IEnumerable<Type> Concrete(Assembly scanned, Type root)
        => scanned.GetExportedTypes().Where(type => type is { IsAbstract: false, ContainsGenericParameters: false } && Derives(type.BaseType, root));

    private static bool Derives(Type? type, Type root)
        => type switch {
            null => false,
            { IsGenericType: true } generic when generic.GetGenericTypeDefinition() == root => true,
            _ when type == root => true,
            _ => Derives(type.BaseType, root),
        };

    // --- [HOST_MEMBERS]

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "RegisterType")]
    private static extern void RegisterType(UserData? owner, Type type);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "ON_UserData_RegisterCustomUserData")]
    private static extern void RegisterNative([UnsafeAccessorType("UnsafeNativeMethods, RhinoCommon")] object? owner, string name, Guid type, Guid classId);
}
