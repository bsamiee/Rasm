using Taraz.CSharp;
using Taraz.CSharp.Interop;
using Xunit;

namespace Taraz.Tests.CSharp.Interop;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RefusedArgumentTests {
    private static readonly (string Path, string Content) s_arguments = MetadataReferences.Table(typeof(RefusedArgumentRule).Assembly, "Arguments.txt");

    [Fact]
    public Task TheMetricThatReachesTheTreeDeterminesWhetherPruningIsSound()
        => new CSharpCodeFixTest<RefusedArgumentRule, CSharpCodeFix> {
            TestState = { AdditionalFiles = { s_arguments } },
            TestCode = """
                using System.Collections.Generic;
                using SuperClusterKDTree;

                internal static class Index {
                    internal static void Build(IReadOnlyList<double>[] points, int[] nodes) {
                        _ = KDTree.Create(points, nodes, {|TNET0207:DistanceMetrics.CosineDistance|});
                        KDTree<double, double, int> tree = new(2, points, nodes, {|TNET0207:KDTree.CosineDistance<double>|});
                        tree.Metric = {|TNET0207:static (left, right) => KDTree.CosineDistance(right, left)|};
                    }

                    internal static void Selected(KDTree<double, double, int> tree, bool choose) {
                        var metric = tree.Metric;
                        if (choose) metric = KDTree.CosineDistance<double>;
                        else metric = static (a, b) => KDTree.CosineDistance(a, b);
                        tree.Metric = {|TNET0207:metric|};
                        if (choose) metric = KDTree.EuclideanDistance<double>;
                        tree.Metric = metric;
                    }

                    internal static void Assigned(IReadOnlyList<double>[] points, int[] nodes) {
                        KDTree<double, double, int> tree = KDTree.Create(points, nodes, DistanceMetrics.EuclideanDistance);
                        var metric = tree.Metric;
                        metric = KDTree.CosineDistance<double>;
                        tree.Metric = {|TNET0207:metric|};
                        metric = KDTree.EuclideanDistance<double>;
                        tree.Metric = metric;
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task AllowsCoordinateMetricsAndPairwiseCosine()
        => new CSharpCodeFixTest<RefusedArgumentRule, CSharpCodeFix> {
            TestState = { AdditionalFiles = { s_arguments } },
            TestCode = """
                using System;
                using System.Collections.Generic;
                using SuperClusterKDTree;

                internal static class Index {
                    internal static double Compare(IReadOnlyList<double>[] points, int[] nodes, Func<IReadOnlyList<double>, IReadOnlyList<double>, double> custom) {
                        KDTree<double, double, int> tree = new(2, points, nodes, custom);
                        tree.Metric = KDTree.EuclideanDistance<double>;
                        return KDTree.CosineDistance(points[0], points[1]);
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);
}
