using System.Globalization;
using System.Text.Json;
using static RpoHub.FsPreview.RpoText;

namespace RpoHub.FsPreview;

internal sealed record Claim(long Id, int Quantity, int Key, string Tax, string Kind, string Registered,
    string Payer, string Changed, string Name, string City, string Postal, string Street)
{
    internal bool Group => Kind == "§4b";
    internal bool Vat => Kind != "Income";
    internal static Claim Parse(long id,int quantity,JsonElement row,bool vat) =>
        new(id,quantity,Rules.Key(Field(row,"ICO")),Field(row,vat ? "IC_DPH" : "DIC"),
            vat ? Field(row,"DRUH_REG_DPH") : "Income",Field(row,"DATUM_REG"),Field(row,"PLAT_DPH_OD"),
            Field(row,"DATUM_ZMENY_DRUHU_REG"),Field(row,"NAZOV_DS"),Field(row,"OBEC"),Field(row,"PSC"),
            Field(row,"ULICA_CISLO"));
}

internal sealed class ClaimSet
{
    private readonly Dictionary<int,string> first = [];
    private readonly HashSet<int> multiple = [];
    private readonly Dictionary<string,int> owners = [];
    private readonly HashSet<string> shared = [];
    private readonly HashSet<string> groups = [];
    private readonly HashSet<(int,string)> members = [];
    private readonly HashSet<(int,string)> variants = [];

    public ClaimSet(IEnumerable<Claim> claims)
    {
        foreach (var x in claims)
        {
            if (x.Group)
            {
                groups.Add(x.Tax);
                if (x.Key >= 0 && !members.Add((x.Key,x.Tax))) variants.Add((x.Key,x.Tax));
                continue;
            }
            if (x.Key >= 0 && !first.TryAdd(x.Key,x.Tax)) multiple.Add(x.Key);
            if (!owners.TryAdd(x.Tax,x.Key)) shared.Add(x.Tax);
        }
    }

    public string? Conflict(Claim x)
    {
        if (groups.Contains(x.Tax) && owners.ContainsKey(x.Tax)) return "MixedGroup";
        if (x.Group) return variants.Contains((x.Key,x.Tax)) ? "MemberVariants" : null;
        if (multiple.Contains(x.Key)) return "MultipleRegistrations";
        return shared.Contains(x.Tax) ? "SharedIndividual" : null;
    }
}

internal readonly record struct Outcome(string Status, string Reason);
internal static class Rules
{
    internal static int Key(string value) => value.Length == 0 ? -1 :
        value.Length == 8 && value.All(char.IsAsciiDigit) ? int.Parse(value,CultureInfo.InvariantCulture) : -2;

    private static string? CheckDates(Claim row, DateOnly d, DateOnly? start)
    {
        if (!row.Vat) return null;
        if (row.Kind is not ("§4" or "§4b" or "§5" or "§7" or "§7a")) return "UnknownCategory";
        if (row.Registered == "") return "MissingDate";
        foreach (string value in new[]{row.Registered,row.Payer,row.Changed})
        {
            if (value.Length == 0) continue;
            if (!DateOnly.TryParseExact(value,"dd.MM.yyyy",CultureInfo.InvariantCulture,DateTimeStyles.None,out var date))
                return "InvalidDate";
            if (date > d) return "FutureDate";
            if (date < start) return "BeforeEstablishment";
        }
        bool payer = row.Kind is "§4" or "§4b" or "§5";
        return payer != (row.Payer != "") ? "CategoryDate" : null;
    }

    internal static Outcome Decide(Claim row, Candidate c, ClaimSet set, DateOnly date, Evidence e)
    {
        if (row.Vat ? row.Tax.Length != 12 || !row.Tax.StartsWith("SK",StringComparison.Ordinal)
                       || !row.Tax.Skip(2).All(char.IsAsciiDigit)
                    : row.Tax.Length != 10 || !row.Tax.All(char.IsAsciiDigit))
            return new("Review","InvalidTax");
        if (row.Key < 0) return new("Unmatched",row.Key == -1 ? "MissingIco" : "NonStandardIco");
        if (c.Count > 1) return new("Ambiguous","AmbiguousIco");
        if (c.Hold is "DateBoundary" or "PeriodConflict" or "UnclearForm" or "ActiveIcoEndConflict") return new("Review",c.Hold);
        if (c.Count == 0) return new("Unmatched",c.Hold!);
        if (!c.InScope) return new("Excluded","OutsideScope");
        if (set.Conflict(row) is string conflict) return new("Review",conflict);
        if (CheckDates(row,date,c.Row.Established) is string issue) return new("Review",issue);
        if (e.Conflict) return new("Conflict","IdentityConflict");
        if (c.Row.Warning) return new("Review","RpoWarning");
        if (e.Uncertain) return new("Review","TextPeriod");
        if (e.Name == '+' && e.SameSeat) return new("Reliable","Corroborated");
        if (e.Name == '+' || e.SameSeat) return new("Reliable","Partial");
        return new("Limited","UniqueIco");
    }
}
