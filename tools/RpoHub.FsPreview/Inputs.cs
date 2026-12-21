using Microsoft.Data.SqlClient;
using RpoHub.Infrastructure;
using System.Data;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace RpoHub.FsPreview;

internal record Publication(long Id, string Source, DateOnly Date, long Items, long Distinct, string Sha, Guid File)
{
    internal bool Vat => Source == "FS_DPHS";
}

internal record Checkpoint(Guid Batch, DateOnly Date, int Applied);

internal sealed class RpoNotReadyException(string message) : InvalidOperationException(message);

internal sealed class Inputs(string fsDatabase, string rpoDatabase, bool operational = false) : IDisposable
{
    private readonly SqlConnection fs = Open(fsDatabase, operational: operational);
    private readonly SqlConnection rpo = Open(rpoDatabase, operational: operational);

    internal static SqlConnection Open(string catalog, bool publish = false, bool operational = false)
    {
        var settings = new SqlConnectionStringBuilder
        {
            DataSource = "lpc:" + Environment.MachineName, InitialCatalog = catalog, IntegratedSecurity = true,
            ApplicationIntent = publish ? ApplicationIntent.ReadWrite : ApplicationIntent.ReadOnly,
            Encrypt = SqlConnectionEncryptOption.Optional, ConnectRetryCount = 0, Pooling = false,
            ApplicationName = publish ? "RpoHub.FsPublish" : "RpoHub.FsPreview"
        };
        bool test = Regex.IsMatch(catalog, @"\ARpoHub_Test_[a-zA-Z0-9_]+\z");
        if (!test && (!operational || !FsOperationalTarget.Allows(settings, catalog)))
            throw new ArgumentException("FS target is outside the database allowlist.");

        var db = new SqlConnection(settings.ConnectionString);
        try
        {
            db.Open();
            if (db.Database != catalog) throw new InvalidOperationException("Unexpected catalog.");
            if (!test) FsOperationalTarget.RequireEnabled(db);
            return db;
        }
        catch
        {
            db.Dispose();
            throw;
        }
    }

    private static SqlCommand Query(SqlConnection db, string sql) => new(sql, db) { CommandTimeout = 900 };
    private static DateOnly? Day(SqlDataReader r, int i) => r.IsDBNull(i) ? null : DateOnly.FromDateTime(r.GetDateTime(i));

    public Checkpoint Watermark()
    {
        using var cmd = Query(rpo, """
            SELECT TOP (1) b.Id,b.SnapshotDate, COUNT(*) OVER()
            FROM etl.ImportBatch b
            WHERE b.SourceCode='RPO' AND b.BatchKind IN ('Initialization','Daily')
              AND NOT EXISTS (SELECT 1 FROM etl.ImportBatch x WHERE x.SourceCode='RPO'
                  AND x.BatchKind IN ('Initialization','Daily') AND (x.Status<>'Completed' OR x.AppliedAtUtc IS NULL))
              AND NOT EXISTS (SELECT 1 FROM raw.SourceRecord r
                  WHERE r.SourceCode='RPO' AND r.NormalizedAtUtc IS NULL)
              AND NOT EXISTS (SELECT 1 FROM raw.SourceRecord r
                  WHERE r.SourceCode='RPO' AND r.LegalLifecycleNormalizedAtUtc IS NULL)
              AND APPLOCK_TEST('public','RpoHub:RPO:Sync','Shared','Session')=1
            ORDER BY b.SnapshotDate DESC OPTION(MAXDOP 1)
            """);
        using var r = cmd.ExecuteReader();
        if (!r.Read()) throw new RpoNotReadyException("No clean applied RPO checkpoint.");
        return new(r.GetGuid(0), Day(r, 1)!.Value, r.GetInt32(2));
    }

    public Publication Selected(string source)
    {
        using var cmd = Query(fs, """
            SELECT TOP (1) p.PublicationId,b.SnapshotDate,p.ItemCount,p.DistinctCount,
                CONVERT(varchar(64),p.ArchiveSha256,2),p.ImportFileId
            FROM etl.FsPublication p JOIN etl.ImportBatch b ON b.Id=p.ImportBatchId
            WHERE p.IsSelected=1 AND p.SourceCode=@source AND b.SourceCode=p.SourceCode
            ORDER BY b.SnapshotDate DESC
            """);
        cmd.Parameters.Add("@source", SqlDbType.VarChar, 30).Value = source;
        using var r = cmd.ExecuteReader();
        if (!r.Read()) throw new InvalidOperationException($"Missing {source}.");
        return new(r.GetInt64(0),source,Day(r,1)!.Value,r.GetInt64(2),r.GetInt64(3),r.GetString(4),r.GetGuid(5));
    }

    public List<Claim> Claims(Publication p)
    {
        var rows = new List<Claim>(checked((int)p.Distinct));
        using var cmd = Query(fs, """
            SELECT RawRecordId,Quantity,JsonData FROM registry.FsObservation(@p) OPTION(MAXDOP 1)
            """);
        cmd.Parameters.Add("@p", SqlDbType.BigInt).Value = p.Id;
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            using var json = JsonDocument.Parse(r.GetString(2));
            rows.Add(Claim.Parse(r.GetInt64(0), r.GetInt32(1), json.RootElement, p.Vat));
        }
        rows.Sort((x,y) => x.Id.CompareTo(y.Id));
        if (rows.Count != p.Distinct || rows.Sum(x => (long)x.Quantity) != p.Items)
            throw new InvalidDataException("Publication totals disagree.");
        for (int i = 1; i < rows.Count; ++i)
            if (rows[i-1].Id == rows[i].Id) throw new InvalidDataException("Overlapping membership.");
        return rows;
    }

    // Read narrow, serial streams. A single multi-way join on the isolated restores
    // underestimated the population by three orders of magnitude and spilled to tempdb.
    private sealed class Entity(long raw)
    {
        public long Raw { get; } = raw;
        public DateOnly? Established, Terminated;
        public bool Warning = true;
        public int Head;
    }

    public RpoIndex LoadIndex()
    {
        var index = new RpoIndex();
        var entities = new Dictionary<Guid,Entity>();
        var forms = new List<(int Code,DateOnly? Start,DateOnly? End,int Previous)> { default };
        using var cmd = Query(rpo, """
            SELECT SubjectId,CurrentRawRecordId FROM registry.SourceRecord
                WHERE SourceCode='RPO' AND IsCurrent=1 AND SubjectId IS NOT NULL OPTION(MAXDOP 1);
            SELECT SubjectId,EstablishedOn,TerminatedOn,ContainsSourceInconsistency
                FROM registry.SubjectLifecycle WHERE SourceCode='RPO' OPTION(MAXDOP 1);
            SELECT SubjectId,LegalFormCode,ValidFrom,ValidTo,CodelistCode
                FROM registry.SubjectLegalForm WHERE SourceCode='RPO' OPTION(MAXDOP 1);
            SELECT SubjectId,IdentifierValue,ValidFrom,ValidTo FROM registry.SubjectIdentifier
                WHERE IdentifierTypeCode='ICO' AND SourceCode='RPO' AND DATALENGTH(IdentifierValue)=16 OPTION(MAXDOP 1);
            """);
        using var r = cmd.ExecuteReader();
        while (r.Read()) entities.Add(r.GetGuid(0),new Entity(r.GetInt64(1)));
        if (!r.NextResult()) throw new InvalidDataException("Missing lifecycle.");
        while (r.Read())
        {
            if (!entities.TryGetValue(r.GetGuid(0),out var entity)) continue;
            entity.Established=Day(r,1);
            entity.Terminated=Day(r,2);
            entity.Warning=r.IsDBNull(3) || r.GetBoolean(3);
        }
        if (!r.NextResult()) throw new InvalidDataException("Missing forms.");
        while (r.Read())
        {
            if (!entities.TryGetValue(r.GetGuid(0),out var entity)) continue;
            int form=!r.IsDBNull(1) && !r.IsDBNull(4) && r.GetString(4)=="CL000056" &&
                int.TryParse(r.GetString(1),out int parsed) ? parsed : 0;
            forms.Add((form,Day(r,2),Day(r,3),entity.Head));
            entity.Head=forms.Count-1;
        }
        if (!r.NextResult()) throw new InvalidDataException("Missing identifiers.");
        while (r.Read())
        {
            int key=Rules.Key(r.GetString(1));
            Guid id=r.GetGuid(0);
            if (key<0 || !entities.TryGetValue(id,out var entity)) continue;
            int cursor=entity.Head;
            do
            {
                var form=forms[cursor];
                index.Add(key,new(Day(r,2),Day(r,3),id,entity.Raw,entity.Established,entity.Terminated,
                    entity.Warning,form.Code,form.Start,form.End));
                cursor=form.Previous;
            } while (cursor!=0);
        }
        return index;
    }

    public Dictionary<long, RpoText> Evidence(long[] ids, DateOnly date)
    {
        var result = new Dictionary<long, RpoText>(ids.Length);
        if (ids.Length == 0) return result;
        using var cmd = Query(rpo, """
            SELECT r.Id,r.JsonData FROM OPENJSON(@ids) WITH (Id bigint '$') k
            INNER LOOP JOIN raw.SourceRecord r ON r.Id=k.Id
            WHERE r.SourceCode='RPO' OPTION(MAXDOP 1)
            """);
        cmd.Parameters.Add("@ids",SqlDbType.NVarChar,-1).Value = JsonSerializer.Serialize(ids);
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            using var doc = JsonDocument.Parse(r.GetString(1));
            result.Add(r.GetInt64(0), RpoText.Parse(doc.RootElement, date));
        }
        if (result.Count != ids.Length) throw new InvalidDataException("Missing pinned raw evidence.");
        return result;
    }

    public void Dispose()
    {
        fs.Dispose();
        rpo.Dispose();
    }
}
