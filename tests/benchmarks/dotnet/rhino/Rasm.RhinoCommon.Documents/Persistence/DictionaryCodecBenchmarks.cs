using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rhino.Collections;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Persistence;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Persistence")]
public class DictionaryCodecBenchmarks {
    private static readonly DictionaryCodec<HashMap<Guid, Guid>> s_codec = ArchivableDictionaries.Json<HashMap<Guid, Guid>>("rasm.bench.assignments", version: 1);
    private HashMap<Guid, Guid> _assignments = [];
    private ArchivableDictionary? _stored;

    [Params(128, 10_000)]
    public int Assignments { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _assignments = toHashMap(new DeterministicLcg(344u).Generate(Assignments, static (rng, index) => {
            (uint material, DeterministicLcg next) = rng.NextUInt32();
            return ((new Guid(index, 0x5241, 0x534d, 0, 0, 0, 0, 0, 0, 0, 1), new Guid(material % 64u, 0x4d41, 0x5452, 0, 0, 0, 0, 0, 0, 0, 2)), next);
        }).Items);
        _stored = ToDictionary();
        Verify();
    }

    [Benchmark]
    public ArchivableDictionary ToDictionary() => s_codec.ToDictionary(_assignments).ThrowIfFail();

    [Benchmark]
    public StoredRecord<HashMap<Guid, Guid>> FromDictionary() => s_codec.FromDictionary(ProceduralFixtures.Required(_stored)).ThrowIfFail();

    [GlobalCleanup]
    public void Verify()
        => DigestValidator.Require("codec", FromDictionary() is StoredRecord<HashMap<Guid, Guid>>.Decoded { Value: var decoded } && decoded == _assignments);
}
