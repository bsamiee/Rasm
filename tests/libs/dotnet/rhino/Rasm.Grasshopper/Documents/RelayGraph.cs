using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Undo;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed record RelayGraph(Document Document, Seq<Relay> Relays) {
    private readonly HashMap<Guid, int> _places = toHashMap(Relays.Map(static (relay, at) => (relay.InstanceId, at)));

    internal Relay this[int at] => Relays[at];

    internal static IO<RelayGraph> Of(int count, params Seq<(int Source, int Target)> wires)
        => Of(toSeq(Enumerable.Range(0, count)).Map(static _ => new Relay()).Strict(), wires);

    internal static IO<RelayGraph> Of(Seq<Relay> relays, params Seq<(int Source, int Target)> wires)
        => from document in GrasshopperHost.Inert
           from wired in IO.lift(() => {
               Assert.All(relays, relay => Assert.True(document.Objects.Add(relay)));
               Assert.All(wires, wire => Assert.True(Connections.Connect(relays[wire.Source], relays[wire.Target], ActionList.Empty)));
           }).OnMainThread
           select new RelayGraph(document, relays);

    internal int At(Guid id) => _places[id];

    internal Seq<int> Sources(int at) => Ends(at, static relay => relay.Inputs);

    internal Seq<int> Recipients(int at) => Ends(at, static relay => relay.Outputs);

    private Seq<int> Ends(int at, Func<IParameter, Connections> side)
        => toSeq(side(Assert.IsType<IParameter>(Document.Objects.Find(Relays[at].InstanceId), exactMatch: false)).Forwards).Map(At).Strict();
}
