using System.Globalization;
using LinqToDB.Data;
using NodaTime;
using Npgsql;
using Rasm.Storage.Records;
using Rasm.Traversals;
using Weasel.Postgresql.Tables;
using Weasel.Postgresql.Tables.Partitioning;

namespace Rasm.Databases.Postgres;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record Finding(string Subject, string Reason, string? Remedy);

internal sealed class PostgresMaintenance(PostgresSources sources, PostgresSchema schema, Maintenance policy, bool inspect,
    Func<SqlAccess, Func<DataConnection, IO<Either<MaintenanceStep.Finding, Seq<MaintenanceStep.Finding>>>>,
        IO<Either<MaintenanceStep.Finding, Seq<MaintenanceStep.Finding>>>> read) {
    private sealed record MaintenanceCommand(string Subject, long Count, string Statement);

    private readonly string _minimumBytes = sources.Address.Limits.MinimumMaintenanceBytes.ToString(CultureInfo.InvariantCulture);
    private readonly string _maximumWaste = sources.Address.Limits.MaximumWastePercent.ToString(CultureInfo.InvariantCulture);

    internal static Fin<Func<DataConnection, Instant, IO<Seq<MaintenanceStep>>>> Run(PostgresSources sources, Maintenance policy, bool inspect,
        Func<SqlAccess, Func<DataConnection, IO<Either<MaintenanceStep.Finding, Seq<MaintenanceStep.Finding>>>>,
            IO<Either<MaintenanceStep.Finding, Seq<MaintenanceStep.Finding>>>> read)
        => PostgresSchema.Read(sources)
            .Map<Func<DataConnection, Instant, IO<Seq<MaintenanceStep>>>>(schema => new PostgresMaintenance(sources, schema, policy, inspect, read).Execute);

    private IO<Seq<MaintenanceStep>> Execute(DataConnection db, Instant at) {
        Seq<string> relations = schema.Tables.Map(static plan => plan.Table.Identifier.ToString())
            + schema.Events.Choose(static item => item is Table table ? Some(table.Identifier.ToString()) : None);
        string kept = "SELECT unnest(to_regclass(root) || ARRAY(SELECT relid FROM pg_partition_tree(to_regclass(root))))"
            + $" FROM unnest({SqlCheck.Listed(relations)}) AS root";
        string silent = policy.SilentSubscribers.Match(
            Some: span => $"(database = current_database() AND starts_with(slot_name, {PostgresSources.Owner(sources.Address)})"
                + $" AND inactive_since <= {(at - span).ToDateTimeOffset().FormatSqlValue()})",
            None: static () => "false");
        return from probe in IO.liftAsync(env => db.QueryToArrayAsync(
                   static row => (StatTuple: row.GetBoolean(0), TextSearch: row.GetBoolean(1)),
                   "SELECT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pgstattuple')"
                   + " AND COALESCE(has_function_privilege(to_regprocedure('pgstatindex(regclass)'), 'EXECUTE'), false)"
                   + " AND COALESCE(has_function_privilege(to_regprocedure('pgstattuple_approx(regclass)'), 'EXECUTE'), false),"
                   + " EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_textsearch')"
                   + " AND COALESCE(has_function_privilege(to_regprocedure('bm25_needs_compaction(regclass)'), 'EXECUTE'), false)"
                   + " AND COALESCE(has_function_privilege(to_regprocedure('bm25_compact(regclass)'), 'EXECUTE'), false)",
                   env.Token))
               from done in Changes(at, kept, silent, probe[0]).MapM(change => Apply(db, change))
               from found in Findings(kept, silent, probe[0]).MapM(finding => Observe(db, finding))
               select done.Flatten() + found.Flatten().Distinct();
    }

    private IO<Seq<MaintenanceStep>> Apply(DataConnection db, (Func<MaintenanceCommand, MaintenanceStep> Step, Seq<string> Queries) change) {
        IO<Seq<MaintenanceCommand>> rows = PostgresInterpreter.QueryUnion<MaintenanceCommand>(db, change.Queries);
        return inspect
            ? rows.Map(found => found.Map(change.Step))
            : rows.Bind(found => found.MapM(row =>
                PostgresInterpreter.Run(db, row.Statement).Map(count => change.Step(count switch { < 0 => row, _ => row with { Count = count } }))
                | @catch(
                    static error => error.HasException<PostgresException>(),
                    error => IO.pure<MaintenanceStep>(new MaintenanceStep.Finding(row.Subject, error.Message, row.Statement)))));
    }

    private IO<Seq<MaintenanceStep>> Observe(DataConnection db, (Seq<SqlAccess> Observers, Seq<string> Queries, bool RequireStandby) finding) {
        IO<Seq<MaintenanceStep.Finding>> Query(DataConnection connection)
            => PostgresInterpreter.QueryUnion<Finding>(connection, finding.Queries)
                .Map(static rows => rows.Map(static row => new MaintenanceStep.Finding(row.Subject, row.Reason, Optional(row.Remedy))));

        IO<Either<MaintenanceStep.Finding, Seq<MaintenanceStep.Finding>>> Inspect(SqlAccess access)
            => access is SqlAccess.Direct
                ? Query(db).Map(Right<MaintenanceStep.Finding, Seq<MaintenanceStep.Finding>>)
                : (read(access, connection => finding.RequireStandby && access is SqlAccess.Read
                        ? PostgresInterpreter.Scalar<bool>(connection, "SELECT pg_is_in_recovery()").Bind(inRecovery => inRecovery
                            ? Query(connection).Map(Right<MaintenanceStep.Finding, Seq<MaintenanceStep.Finding>>)
                            : IO.pure(Left<MaintenanceStep.Finding, Seq<MaintenanceStep.Finding>>(new MaintenanceStep.Finding(
                                nameof(SqlAccess.Read),
                                "standby route resolved to primary, so standby maintenance checks were skipped"))))
                        : Query(connection).Map(Right<MaintenanceStep.Finding, Seq<MaintenanceStep.Finding>>))
                    | @catch(
                        static error => StorageReason.Unsupported.IsCauseOf(error)
                            || StorageReason.Unavailable.IsCauseOf(error)
                            || StorageReason.AccessDenied.IsCauseOf(error)
                            || error.HasException<PostgresException>(),
                        error => IO.pure(Left<MaintenanceStep.Finding, Seq<MaintenanceStep.Finding>>(
                            new MaintenanceStep.Finding(access.ToString(), error.Message)))));

        return finding.Observers.MapM(Inspect).Map(static seen => {
            (Seq<MaintenanceStep.Finding> skipped, Seq<Seq<MaintenanceStep.Finding>> observed) = seen.PartitionSequence();
            return !skipped.IsEmpty
                ? skipped.Map<MaintenanceStep>(identity)
                : observed.Tail
                    .Map(static rows => toSet(rows.Map(static row => row.Subject)))
                    .Fold(observed[0], static (held, subjects) => held.Filter(row => subjects.Contains(row.Subject)))
                    .Map<MaintenanceStep>(identity);
        });
    }

    private Seq<(Func<MaintenanceCommand, MaintenanceStep> Step, Seq<string> Queries)> Changes(Instant at, string kept, string silent,
        (bool StatTuple, bool TextSearch) features) {
        Seq<(Seq<SqlCheck> Ahead, Seq<string> Aged)> windows = schema.Tables.Map(table => table.Periods(at)).Strict();
        string drop = SqlCheck.Literal($"SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE NOT active AND {silent} AND slot_name = ");
        return [
            (static row => new MaintenanceStep.Created(row.Subject), windows
                .Bind(static window => window.Ahead)
                .Map(static check => $"SELECT subject, 1::bigint, array_to_string(sql, ';') FROM ({check.Query}) AS missing(subject, sql, rewrites, hazard)")),
            (static row => new MaintenanceStep.Removed(row.Subject, row.Count), [
                .. windows.Bind(static window => window.Aged),
                $"SELECT slot_name, 1::bigint, {drop} || quote_literal(slot_name) FROM pg_replication_slots WHERE NOT active AND {silent}",
                "SELECT indexrelid::regclass::text, 1::bigint, format('DROP INDEX CONCURRENTLY %s', indexrelid::regclass)"
                + $" FROM pg_index JOIN pg_class ON oid = indexrelid WHERE indrelid IN ({kept}) AND NOT indisvalid AND relname ~ '_cc(new|old)[0-9]*$'"
                + " AND NOT EXISTS (SELECT 1 FROM pg_stat_progress_create_index WHERE index_relid = oid)",
            ]),
            (static row => new MaintenanceStep.Rebuilt(row.Subject), [
                "SELECT name, 1::bigint, format('ALTER EXTENSION %I UPDATE', name) FROM pg_available_extensions"
                + $" WHERE name = ANY({SqlCheck.Listed(schema.Extensions)}) AND installed_version <> default_version",
                "SELECT indexrelid::regclass::text, 1::bigint, format('REINDEX INDEX CONCURRENTLY %s', indexrelid::regclass)"
                + " FROM pg_index JOIN pg_class ON oid = indexrelid JOIN pg_am ON pg_am.oid = relam"
                + $" WHERE indrelid IN ({kept}) AND relkind = 'i'"
                + " AND NOT EXISTS (SELECT 1 FROM pg_stat_progress_create_index WHERE index_relid = pg_index.indexrelid)"
                + " AND ((NOT indisvalid AND relname !~ '_cc(new|old)[0-9]*$')"
                + (features.StatTuple
                    ? $" OR CASE WHEN indisvalid AND amname = 'btree' AND pg_relation_size(indexrelid) > {_minimumBytes}"
                        + $" THEN 100 - (pgstatindex(indexrelid)).avg_leaf_density > {_maximumWaste} ELSE false END)"
                    : ")"),
                .. features.TextSearch
                    ? Seq("SELECT indexrelid::regclass::text, 1::bigint, format('SELECT bm25_compact(%L::regclass)', indexrelid::regclass)"
                        + " FROM pg_index JOIN pg_class ON oid = indexrelid JOIN pg_am ON pg_am.oid = relam"
                        + $" WHERE indrelid IN ({kept}) AND CASE WHEN amname = 'bm25' THEN bm25_needs_compaction(indexrelid) ELSE false END")
                    : Seq<string>(),
            ]),
        ];
    }

    private Seq<(Seq<SqlAccess> Observers, Seq<string> Queries, bool RequireStandby)> Findings(string kept, string silent, (bool StatTuple, bool TextSearch) features) {
        string limit = PostgresInterpreter.Milliseconds(sources.Address.Limits.Transaction);
        string prefixMatch = string.Join(" AND ", Seq("indkey::int2[]", "indoption::int2[]", "indclass::oid[]", "indcollation::oid[]")
            .Map(static col => $"(wide.{col})[0:narrow.indnatts - 1] = (narrow.{col})[0:narrow.indnatts - 1]"));
        bool usesTextSearch = schema.Extensions.Exists(static ext => string.Equals(ext, "pg_textsearch", StringComparison.Ordinal));
        return [
            ([SqlAccess.Direct], [
                "SELECT db.datname, issue.reason, issue.remedy FROM pg_database AS db CROSS JOIN LATERAL (VALUES"
                + " (greatest(age(db.datfrozenxid), mxid_age(db.datminmxid)) > 2 * current_setting('autovacuum_freeze_max_age')::bigint,"
                + " format('oldest transaction id is %s transactions old, past twice autovacuum_freeze_max_age', greatest(age(db.datfrozenxid), mxid_age(db.datminmxid))),"
                + " 'VACUUM (FREEZE)'),"
                + " (db.datname = current_database() AND db.datcollversion <> pg_database_collation_actual_version(db.oid),"
                + " format('text was sorted by collation version %s and is now sorted by %s', db.datcollversion, pg_database_collation_actual_version(db.oid)),"
                + " format('REINDEX DATABASE CONCURRENTLY %1$I; ALTER DATABASE %1$I REFRESH COLLATION VERSION', db.datname)),"
                + " (db.datname = current_database() AND db.datlocprovider <> 'b' AND db.datcollate NOT IN ('C', 'POSIX'),"
                + " format('collation %s is not in C order, so no index serves a prefix scan of an entity column', db.datcollate),"
                + " format('CREATE DATABASE %I LOCALE_PROVIDER builtin BUILTIN_LOCALE ''C.UTF-8'' TEMPLATE template0', db.datname || '_c'))"
                + " ) AS issue(hit, reason, remedy) WHERE issue.hit",
                "SELECT collname, format('text was sorted by version %s and is now sorted by %s', collversion, pg_collation_actual_version(oid)),"
                + " format('REINDEX DATABASE CONCURRENTLY %I; ALTER COLLATION %s REFRESH VERSION', current_database(), oid::regcollation)"
                + $" FROM pg_collation WHERE collversion <> pg_collation_actual_version(oid) AND oid IN (SELECT attcollation FROM pg_attribute WHERE attrelid IN ({kept}))",
                "WITH slots AS (SELECT * FROM pg_replication_slots)"
                + " SELECT slot_name, coalesce('lost its place: ' || invalidation_reason,"
                + " format('read by nobody since %s and keeps %s of WAL', inactive_since, pg_size_pretty(pg_current_wal_lsn() - restart_lsn))),"
                + " format('SELECT pg_drop_replication_slot(%L)', slot_name) FROM slots"
                + $" WHERE NOT active AND (database IS NULL OR database = current_database()) AND NOT {silent}"
                + " UNION ALL SELECT 'max_replication_slots', format('%s of %s slots are taken, so a new subscriber or standby is refused',"
                + " count(*), current_setting('max_replication_slots')), format('ALTER SYSTEM SET max_replication_slots = %s', 2 * count(*))"
                + " FROM slots HAVING count(*) >= current_setting('max_replication_slots')::bigint"
                + " UNION ALL SELECT 'synchronized_standby_slots', 'a feed can confirm changes that a standby has yet to receive, and lose them in a failover',"
                + " format('ALTER SYSTEM SET synchronized_standby_slots = %L', string_agg(slot_name, ', '))"
                + " FROM slots WHERE slot_type = 'physical' AND active AND current_setting('synchronized_standby_slots') = ''"
                + " AND EXISTS (SELECT 1 FROM slots WHERE failover) HAVING count(*) > 0",
                $"SELECT format('%s %s', application_name, pid), format('in one transaction since %s, past a limit of {limit}, and now %s', xact_start, state),"
                + " format('SELECT pg_terminate_backend(%s)', pid) FROM pg_stat_activity"
                + $" WHERE datname = current_database() AND backend_type = 'client backend' AND pid <> pg_backend_pid() AND xact_start < now() - interval '{limit}'",
                "SELECT gid, format('prepared since %s and holds its locks', prepared), format('ROLLBACK PREPARED %L', gid)"
                + " FROM pg_prepared_xacts WHERE database = current_database()",
                "SELECT 'pg_notify', format('%s%% of its queue is full, as a listener sits in an open transaction', round(100 * pg_notification_queue_usage())), NULL"
                + " WHERE pg_notification_queue_usage() > 0.5",
                "SELECT narrow.indexrelid::regclass::text, format('its columns also open %s', string_agg(wide.indexrelid::regclass::text, ', ')),"
                + " format('DROP INDEX %s%s', CASE held.relkind WHEN 'i' THEN 'CONCURRENTLY ' ELSE '' END, narrow.indexrelid::regclass)"
                + " FROM pg_index AS narrow JOIN pg_index AS wide ON wide.indrelid = narrow.indrelid AND wide.indexrelid <> narrow.indexrelid"
                + " JOIN pg_class AS held ON held.oid = narrow.indexrelid JOIN pg_class AS other ON other.oid = wide.indexrelid AND other.relam = held.relam"
                + $" WHERE narrow.indrelid IN ({kept}) AND NOT held.relispartition AND NOT narrow.indisunique AND narrow.indisvalid AND wide.indisvalid"
                + " AND narrow.indnatts <= wide.indnkeyatts AND coalesce(narrow.indpred, narrow.indexprs, wide.indpred, wide.indexprs) IS NULL"
                + $" AND (narrow.indnatts < wide.indnatts OR wide.indisunique OR narrow.indexrelid > wide.indexrelid) AND {prefixMatch}"
                + " GROUP BY narrow.indexrelid, held.relkind",
                "SELECT DISTINCT CASE WHEN stats.empty THEN indrelid::regclass::text ELSE indexrelid::regclass::text END,"
                + " CASE WHEN stats.empty THEN format('no row statistics for %s, so ivfflat lists cannot be sized', indrelid::regclass)"
                + " ELSE format('trained for %s lists, and %s fit its rows', held.lists, fit.lists) END,"
                + " CASE WHEN stats.empty THEN format('ANALYZE %s', indrelid::regclass)"
                + " ELSE format('ALTER INDEX %1$s SET (lists = %2$s); REINDEX INDEX CONCURRENTLY %1$s', indexrelid::regclass, fit.lists) END"
                + " FROM pg_index JOIN pg_class AS idx ON idx.oid = indexrelid JOIN pg_class AS tbl ON tbl.oid = indrelid JOIN pg_am ON pg_am.oid = idx.relam,"
                + " LATERAL (SELECT tbl.reltuples <= 0 AND pg_relation_size(indrelid) > 0 AS empty) AS stats,"
                + $" LATERAL (SELECT {PostgresSchema.Trained("indexrelid")} AS lists) AS held, LATERAL (SELECT {PostgresSchema.Lists("indrelid")} AS lists) AS fit"
                + $" WHERE indrelid IN ({kept}) AND amname = 'ivfflat'"
                + " AND (stats.empty OR (tbl.reltuples > 0 AND fit.lists NOT BETWEEN held.lists / 2 AND held.lists * 2))",
                Misset(
                    ("autovacuum", "off", "dead rows and old transaction ids are never reclaimed", "on"),
                    ("track_counts", "off", "autovacuum sees no change and never runs", "on"),
                    ("fsync", "off", "a crash loses committed writes", "on"),
                    ("full_page_writes", "off", "a crash leaves torn pages", "on"),
                    ("wal_level", "minimal", "no standby and no subscriber can follow this server", "replica"),
                    ("max_slot_wal_keep_size", "-1", "one silent subscriber keeps WAL until the disk is full", "64GB"),
                    ("idle_replication_slot_timeout", "0", "an abandoned subscriber is kept forever", "30d")),
                features.StatTuple
                    ? $"WITH heaps AS MATERIALIZED (SELECT oid FROM pg_class WHERE oid IN ({kept}) AND relkind = 'r' AND pg_relation_size(oid) > {_minimumBytes})"
                        + " SELECT oid::regclass::text, format('%s%% dead or free space in %s', round(dead_tuple_percent + approx_free_percent),"
                        + " pg_size_pretty(pg_relation_size(oid))), format('REPACK (CONCURRENTLY, ANALYZE) %s', oid::regclass)"
                        + $" FROM heaps, LATERAL pgstattuple_approx(oid) WHERE dead_tuple_percent + approx_free_percent > {_maximumWaste}"
                    : "SELECT 'pgstattuple', 'pgstattuple is absent or inaccessible, so heap and b-tree bloat cannot be measured',"
                        + " 'CREATE EXTENSION pgstattuple; GRANT pg_stat_scan_tables TO ' || quote_ident(current_user)",
                .. usesTextSearch && !features.TextSearch
                    ? Seq("SELECT 'pg_textsearch', 'pg_textsearch compaction functions are absent or inaccessible, so BM25 compaction was skipped',"
                        + " 'CREATE EXTENSION pg_textsearch'")
                    : Seq<string>(),
            ], false),
            (sources.Replicated ? Seq(SqlAccess.Direct, SqlAccess.Read) : Seq(SqlAccess.Direct), [
                "SELECT root::text, format('%s written on every change and never read since %s', pg_size_pretty(sum(pg_relation_size(indexrelid))),"
                + " coalesce(max(stats_reset)::text, 'it was made')), format('DROP INDEX %s%s', CASE relkind WHEN 'i' THEN 'CONCURRENTLY ' ELSE '' END, root)"
                + " FROM pg_index JOIN pg_stat_user_indexes USING (indexrelid)"
                + " CROSS JOIN LATERAL (SELECT coalesce(pg_partition_root(indexrelid), indexrelid::regclass) AS root) AS tree"
                + " JOIN pg_class ON oid = tree.root"
                + $" WHERE indrelid IN ({kept}) AND NOT indisunique AND indisvalid"
                + " AND NOT EXISTS (SELECT 1 FROM pg_constraint WHERE contype = 'f' AND conrelid = indrelid AND conkey[1] = indkey[0])"
                + $" GROUP BY root, relkind HAVING sum(idx_scan) = 0 AND sum(pg_relation_size(indexrelid)) > {_minimumBytes}",
            ], sources.Replicated),
            ([SqlAccess.Write], [
                "SELECT current_user::text, 'no limit ends an idle or endless transaction of this role, which then holds its locks and stops vacuum',"
                + $" {string.Join(" || '; ' || ", PostgresSchema.Limits(sources.Address.Limits)
                    .Map(static row => $"format('ALTER ROLE %I IN DATABASE %I SET {row.Name} = %L', current_user, current_database(), '{row.Value}')"))}"
                + " WHERE '0' IN (current_setting('idle_in_transaction_session_timeout'), current_setting('transaction_timeout'))",
            ], false),
            .. sources.Replicated
                ? Seq((Observers: Seq(SqlAccess.Read), Queries: Seq(
                    $"SELECT * FROM ({Misset(
                        ("sync_replication_slots", "off", "a subscriber loses its place in a failover to this standby", "on"),
                        ("hot_standby_feedback", "off", "vacuum on its primary cancels long reads here, and subscribers are never carried over", "on"))})"
                    + " AS misset WHERE pg_is_in_recovery()"), RequireStandby: true))
                : Seq<(Seq<SqlAccess> Observers, Seq<string> Queries, bool RequireStandby)>(),
        ];
    }

    private static string Misset(params Seq<(string Name, string Setting, string Reason, string Value)> rules) {
        string rows = string.Join(", ", rules.Map(static rule => $"({string.Join(", ", Seq(rule.Name, rule.Setting, rule.Reason, rule.Value).Map(SqlCheck.Literal))})"));
        return "SELECT pg_settings.name, rule.reason, format('ALTER SYSTEM SET %s = %L', pg_settings.name, rule.value)"
            + $" FROM pg_settings JOIN (VALUES {rows}) AS rule(name, setting, reason, value) ON rule.name = pg_settings.name AND rule.setting = pg_settings.setting";
    }
}
