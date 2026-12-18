using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp;

public sealed class RefusedArgumentTests {
    private static readonly string s_path = Path.Join(
        MetadataReferences.RepositoryRoot, "products/developer/roslyn/taraz", typeof(RefusedArgumentRule).Assembly.GetName().Name, "buildTransitive", "Arguments.txt");

    private static readonly string s_content = File.ReadAllText(s_path);

    [Fact]
    public Task TheMetricThatReachesTheTreeDeterminesWhetherPruningIsSound()
        => new CSharpCodeFixTest<RefusedArgumentRule, CSharpCodeFix> {
            TestState = { AdditionalFiles = { (s_path, s_content) } },
            TestCode = """
                using System.Collections.Generic;
                using SuperClusterKDTree;

                internal static class Index {
                    internal static void Build(IReadOnlyList<double>[] points, int[] nodes) {
                        _ = KDTree.Create(points, nodes, {|TRZ3051:DistanceMetrics.CosineDistance|});
                        KDTree<double, double, int> tree = new(2, points, nodes, {|TRZ3051:KDTree.CosineDistance<double>|});
                        tree.Metric = {|TRZ3051:static (left, right) => KDTree.CosineDistance(right, left)|};
                    }

                    internal static void Selected(KDTree<double, double, int> tree, bool choose) {
                        var metric = tree.Metric;
                        if (choose) metric = KDTree.CosineDistance<double>;
                        else metric = static (a, b) => KDTree.CosineDistance(a, b);
                        tree.Metric = {|TRZ3051:metric|};
                        if (choose) metric = KDTree.EuclideanDistance<double>;
                        tree.Metric = metric;
                    }

                    internal static void Assigned(IReadOnlyList<double>[] points, int[] nodes) {
                        KDTree<double, double, int> tree = KDTree.Create(points, nodes, DistanceMetrics.EuclideanDistance);
                        var metric = tree.Metric;
                        metric = KDTree.CosineDistance<double>;
                        tree.Metric = {|TRZ3051:metric|};
                        metric = KDTree.EuclideanDistance<double>;
                        tree.Metric = metric;
                    }
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task AllowsCoordinateMetricsAndPairwiseCosine()
        => new CSharpCodeFixTest<RefusedArgumentRule, CSharpCodeFix> {
            TestState = { AdditionalFiles = { (s_path, s_content) } },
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
