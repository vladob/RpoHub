using Microsoft.Data.SqlClient;

namespace RpoHub.Infrastructure;

public static class FsOperationalTarget
{
    private const string ProductionCatalog = "RegistersRpo2_20261220";

    public static bool Allows(SqlConnectionStringBuilder target, string database) =>
        target.InitialCatalog == database && target.IntegratedSecurity &&
        database == ProductionCatalog &&
        target.DataSource.Equals("lpc:SRVHPV", StringComparison.OrdinalIgnoreCase);

    public static void RequireEnabled(SqlConnection connection)
    {
        if (!Allows(new SqlConnectionStringBuilder(connection.ConnectionString), connection.Database))
            throw new InvalidOperationException("FS operational writes require the allowlisted local RPO catalog.");

        using var check = connection.CreateCommand();
        check.CommandText = "SELECT etl.FsOperationalEnabled();";
        if (check.ExecuteScalar() is not true)
            throw new InvalidOperationException("FS operational writes are disabled in this database.");
    }
}
