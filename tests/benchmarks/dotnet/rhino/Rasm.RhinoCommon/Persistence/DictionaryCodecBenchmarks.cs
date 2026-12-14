using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Persistence;
using Rhino.Collections;

namespace Rasm.RhinoCommon.Benchmarks.Persistence;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DictionaryCodecRegime {
    Current = 0,
    Older = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Persistence")]
public class DictionaryCodecBenchmarks {
    private const string Name = "rasm.bench.assignments";
    private static readonly DictionaryCodec<HashMap<Guid, Guid>> s_older = ArchivableDictionaries.Json<HashMap<Guid, Guid>>(Name, version: 1);
    private static readonly DictionaryCodec<HashMap<Guid, Guid>> s_current = ArchivableDictionaries.Json(Name, version: 2, Some(new RecordUpgrade<HashMap<Guid, Guid>>(s_older.Decode)));
    private HashMap<Guid, Guid> _assignments = [];
    private ArchivableDictionary? _stored;

    [Params(128, 10_000)]
    public int Assignments { get; init; }

    [ParamsAllValues]
    public DictionaryCodecRegime Regime { get; init; }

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
    public ArchivableDictionary ToDictionary() => (Regime switch {
        DictionaryCodecRegime.Current => s_current,
        DictionaryCodecRegime.Older => s_older,
    }).ToDictionary(_assignments).ThrowIfFail();

    [Benchmark]
    public StoredRecord<HashMap<Guid, Guid>> FromDictionary() => s_current.FromDictionary(ProceduralFixtures.Required(_stored)).ThrowIfFail();

    [GlobalCleanup]
    public void Verify()
        => DigestValidator.Require($"codec-{Regime}", FromDictionary() is StoredRecord<HashMap<Guid, Guid>>.Decoded { Value: var decoded } && decoded == _assignments);
}
