using System.Reflection.Metadata;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;

[assembly: MetadataUpdateHandler(typeof(HotReload))]

namespace Rasm.RhinoCommon.PlugIns;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HotReload {
    private static readonly AtomHashMap<string, IO<Unit>> s_updates = AtomHashMap<string, IO<Unit>>();

    public static IO<Unit> OnUpdate(string name, IO<Unit> update)
        => (IO.lift(Fault.Unless(!string.IsNullOrWhiteSpace(name), RhinoReason.Invalid, nameof(OnUpdate)))
            >> Scopes.Released(() => s_updates.SwapKey(name, current => current.Filter(held => !ReferenceEquals(held, update))))
            >> IO.lift(() => s_updates.AddOrUpdate(name, update))).Scoped();

    public static IO<Seq<(string Name, Fin<Unit> Outcome)>> Update
        => IO.lift(static () => (Name: nameof(Icons), Update: Icons.ClearCache).Cons(toSeq(s_updates.ToHashMap().AsIterable()
                .Select(static row => (Name: row.Key, Update: row.Value)).OrderBy(static row => row.Name, StringComparer.Ordinal))))
            .Bind(static updates => updates.MapM(static row => row.Update.Try().runFin.As().Map(outcome => (row.Name, Outcome: outcome))))
            .OnMainThread;

    internal static void UpdateApplication(Type[]? types)
        => ignore(Session.Run(Update).Map(static rows => rows.Iter(static row => row.Outcome.IfFail(static error => Session.Failed(error)))
            .Return(Session.Current.Iter(static owner => SessionLogger.Told(owner, "Code replaced while Rhino runs")))));
}
