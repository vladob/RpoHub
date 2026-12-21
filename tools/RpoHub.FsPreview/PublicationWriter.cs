using Microsoft.Data.SqlClient;
using System.Data;
using System.Diagnostics;
using System.Text.Json;

namespace RpoHub.FsPreview;

// Explicit test-only entry point. The same catalog owns raw FS observations and RPO subject identifiers.
internal sealed class PublicationWriter : IDisposable
{
    internal const string Version = "FS-008.1";
    private readonly SqlConnection db;
    private readonly Publication publication;
    private readonly Checkpoint checkpoint;
    private readonly long? previous;
    private readonly long? peer;
    private readonly DataTable stage = new();
    public bool AlreadyPublished { get; }

    public PublicationWriter(string catalog, Publication p, Checkpoint h, bool operational)
    {
        publication = p;
        checkpoint = h;
        db = Inputs.Open(catalog, publish: true, operational: operational);
        try
        {
            using var pin = new SqlCommand("""
                SET XACT_ABORT ON;
                DECLARE @rc int,@base bigint,@peer bigint,@resource nvarchar(255)=CONCAT('RpoHub:FS:Match:',@source);
                EXEC @rc=sys.sp_getapplock @Resource=@resource,@LockMode='Exclusive',@LockOwner='Session',@LockTimeout=0;
                IF @rc<0 THROW 51305,'Another attribution run is active.',1;
                BEGIN TRANSACTION;
                SELECT @base=RunId FROM etl.FsMatchRun WHERE SourceCode=@source AND IsCurrent=1;
                SELECT @peer=PublicationId FROM etl.FsSelected(IIF(@source='FS_DPHS','FS_DSRDP','FS_DPHS'),@date);
                EXEC etl.CheckFsInputs @source,@publication,@peer,@rpo,@base;
                SELECT @base,@peer,CASE WHEN EXISTS(
                    SELECT 1 FROM etl.FsMatchRun WHERE RunId=@base AND PublicationId=@publication
                      AND RpoBatchId=@rpo AND RuleVersion=@version AND PeerPublicationId IS NOT DISTINCT FROM @peer
                ) THEN 1 ELSE 0 END;
                COMMIT;
                """,db) {CommandTimeout=120};
            Common(pin);
            pin.Parameters.Add("@date",SqlDbType.Date).Value=p.Date.ToDateTime(TimeOnly.MinValue);
            using (var result = pin.ExecuteReader())
            {
                if (!result.Read()) throw new InvalidDataException("Missing pinned inputs.");
                previous = result.IsDBNull(0) ? null : result.GetInt64(0);
                peer = result.IsDBNull(1) ? null : result.GetInt64(1);
                AlreadyPublished = result.GetInt32(2)==1;
                while (result.NextResult()) { }
            }
            if (AlreadyPublished) return;

            using var create = new SqlCommand("""
                CREATE TABLE #FsStage (
                    RawRecordId bigint PRIMARY KEY, Quantity int NOT NULL,
                    Status varchar(12) COLLATE DATABASE_DEFAULT NOT NULL, ReasonCode varchar(40) COLLATE DATABASE_DEFAULT NOT NULL,
                    RelationKind varchar(12) COLLATE DATABASE_DEFAULT NOT NULL, Category varchar(16) COLLATE DATABASE_DEFAULT NOT NULL,
                    FormCode int NOT NULL, CandidateCount int NOT NULL, CandidateSubjectId uniqueidentifier NULL,
                    RpoRawRecordId bigint NULL, SourceWarning bit NOT NULL, EvidenceCode varchar(6) COLLATE DATABASE_DEFAULT NOT NULL,
                    CandidatesJson varchar(max) COLLATE Latin1_General_100_BIN2_UTF8 NULL, IsProjected bit NOT NULL
                );
                """,db);
            create.ExecuteNonQuery();
            using var schema = new SqlCommand("SELECT TOP (0) * FROM #FsStage",db);
            using var reader = schema.ExecuteReader();
            stage.Load(reader);
        }
        catch { Dispose(); throw; }
    }

    private void Common(SqlCommand cmd)
    {
        cmd.Parameters.Add("@source",SqlDbType.VarChar,30).Value=publication.Source;
        cmd.Parameters.Add("@publication",SqlDbType.BigInt).Value=publication.Id;
        cmd.Parameters.Add("@rpo",SqlDbType.UniqueIdentifier).Value=checkpoint.Batch;
        cmd.Parameters.Add("@version",SqlDbType.VarChar,40).Value=Version;
    }

    internal static bool Project(Claim row,Candidate c,Outcome decision,Evidence evidence) =>
        !row.Group && c.Count==1 && c.Category=="Commercial" && !c.Row.Warning &&
        decision == new Outcome("Reliable","Corroborated") && evidence.Code=="++++Y-";

    internal void Add(Claim row,Candidate c,Outcome decision,Evidence evidence)
    {
        stage.Rows.Add(row.Id,row.Quantity,decision.Status,decision.Reason,row.Group ? "GroupMember" : "Individual",
            c.Category,c.Row.Form,c.Count,c.Count==1 ? c.Row.Subject : DBNull.Value,
            c.Count==1 ? c.Row.Raw : DBNull.Value,c.Row.Warning,c.InScope ? evidence.Code : "-",
            (object?)c.CandidatesJson ?? DBNull.Value,Project(row,c,decision,evidence));
        if (stage.Rows.Count>=4096) Flush();
    }

    private void Flush()
    {
        if (stage.Rows.Count==0) return;
        using var bulk = new SqlBulkCopy(db,SqlBulkCopyOptions.TableLock,null)
            { DestinationTableName="#FsStage", BulkCopyTimeout=180 };
        foreach (DataColumn column in stage.Columns) bulk.ColumnMappings.Add(column.ColumnName,column.ColumnName);
        bulk.WriteToServer(stage);
        stage.Clear();
    }

    public void Publish()
    {
        Flush();
        using var cmd = new SqlCommand("etl.PublishFsDecisions",db)
            {CommandType=CommandType.StoredProcedure,CommandTimeout=1800};
        Common(cmd);
        cmd.Parameters.Add("@base",SqlDbType.BigInt).Value=(object?)previous ?? DBNull.Value;
        cmd.Parameters.Add("@peer",SqlDbType.BigInt).Value=(object?)peer ?? DBNull.Value;
        var watch = Stopwatch.StartNew();
        using var result=cmd.ExecuteReader();
        if (!result.Read()) throw new InvalidDataException("Missing publication result.");
        var stats=Enumerable.Range(0,result.FieldCount).ToDictionary(result.GetName,result.GetValue);
        Console.WriteLine($"{publication.Source} publishMs={watch.ElapsedMilliseconds} {JsonSerializer.Serialize(stats)}");
    }

    public void Dispose()
    {
        stage.Dispose();
        db.Dispose();
    }
}
