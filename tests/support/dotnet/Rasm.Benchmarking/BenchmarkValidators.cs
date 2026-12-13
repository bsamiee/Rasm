using System.Collections.Generic;
using BenchmarkDotNet.Validators;

namespace Rasm.Benchmarking;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class MandatoryCategoryValidator : IValidator {
    public static MandatoryCategoryValidator FailOnError { get; } = new();

    private MandatoryCategoryValidator() { }

    public bool TreatsWarningsAsErrors => true;

    public IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters)
        => validationParameters.Benchmarks
            .Where(static benchmark => benchmark.Descriptor.Categories.Length is 0)
            .Select(static benchmark => new BenchmarkDotNet.Validators.ValidationError(isCritical: true, $"Benchmark '{benchmark.Descriptor.DisplayInfo}' must declare at least one [BenchmarkCategory].", benchmark))
            .ToAsyncEnumerable();
}

public sealed class UniqueArgumentsValidator : IValidator {
    public static UniqueArgumentsValidator FailOnError { get; } = new();

    private UniqueArgumentsValidator() { }

    public bool TreatsWarningsAsErrors => true;

    public IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters)
        => validationParameters.Benchmarks
            .GroupBy(static benchmark => (Method: benchmark.Descriptor.DisplayInfo, Job: benchmark.Job.ResolvedId, Arguments: benchmark.Parameters.DisplayInfo))
            .Where(static group => group.Skip(1).Any())
            .Select(static group => new BenchmarkDotNet.Validators.ValidationError(isCritical: true, $"Duplicate benchmark argument combination '{group.Key.Arguments}' on '{group.Key.Method}'.", group.First()))
            .ToAsyncEnumerable();
}

public sealed class TooManyTestCasesValidator : IValidator {
    private const int Limit = 16;

    public static TooManyTestCasesValidator FailOnError { get; } = new();

    private TooManyTestCasesValidator() { }

    public bool TreatsWarningsAsErrors => true;

    public IAsyncEnumerable<BenchmarkDotNet.Validators.ValidationError> ValidateAsync(ValidationParameters validationParameters)
        => validationParameters.Benchmarks
            .GroupBy(static benchmark => (benchmark.Descriptor, Job: benchmark.Job.ResolvedId))
            .Where(static group => group.Skip(Limit).Any())
            .Select(static group => new BenchmarkDotNet.Validators.ValidationError(isCritical: true, $"Benchmark '{group.Key.Descriptor.DisplayInfo}' has {group.Count()} argument combinations for job '{group.Key.Job}'; limit is {Limit}.", group.First()))
            .ToAsyncEnumerable();
}
