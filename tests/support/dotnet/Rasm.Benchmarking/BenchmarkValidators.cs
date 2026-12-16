using System.Collections.Generic;
using BenchmarkDotNet.Validators;

namespace Rasm.Benchmarking;

internal sealed class BenchmarkCases(int limit) : IValidator {
    public bool TreatsWarningsAsErrors => true;

    public IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters)
        => validationParameters.Benchmarks
            .GroupBy(static benchmark => (benchmark.Descriptor, Job: benchmark.Job.ResolvedId))
            .SelectMany(group => {
                string method = group.Key.Descriptor.DisplayInfo;
                return Seq<Option<string>>(
                        group.Key.Descriptor.Categories.Length is 0 ? Some($"Benchmark '{method}' must declare a category.") : None,
                        group.Count() > limit ? Some($"Benchmark '{method}' has {group.Count()} cases for job '{group.Key.Job}', exceeding {limit}.") : None)
                    .Choose(static message => message)
                    .Map(message => new BenchmarkDotNet.Validators.ValidationError(isCritical: true, message, group.First()))
                    .AsEnumerable()
                    .Concat(group.GroupBy(static benchmark => benchmark.Parameters.DisplayInfo, StringComparer.Ordinal)
                        .Where(static cases => cases.Skip(1).Any())
                        .Select(cases => new BenchmarkDotNet.Validators.ValidationError(isCritical: true,
                            $"Duplicate benchmark arguments '{cases.Key}' on '{method}' for job '{group.Key.Job}'.", cases.First())));
            }).ToAsyncEnumerable();
}
