using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace RpoHub.FsPreview;

internal sealed record Seat(string City, string[] Postcodes, string Street, string Reg, string Building, string Index);
internal sealed record RpoText(string[] Names, Seat[] Seats, bool Uncertain)
{
    internal static string Field(JsonElement value, string key) =>
        value.ValueKind == JsonValueKind.Object && value.TryGetProperty(key, out var item)
            ? item.ToString().Trim() : "";

    internal static RpoText Parse(JsonElement root, DateOnly d)
    {
        bool uncertain = false;
        IEnumerable<JsonElement> Current(string key)
        {
            if (!root.TryGetProperty(key, out var list) || list.ValueKind == JsonValueKind.Null) yield break;
            foreach (var item in list.EnumerateArray())
            {
                string end = Field(item,"validTo");
                if (!DateOnly.TryParseExact(Field(item,"validFrom"),"yyyy-MM-dd",CultureInfo.InvariantCulture,
                        DateTimeStyles.None,out var start)) { uncertain = true; continue; }
                if (start > d) continue;
                if (end != "")
                {
                    if (!DateOnly.TryParseExact(end,"yyyy-MM-dd",CultureInfo.InvariantCulture,DateTimeStyles.None,out var stop)
                        || stop < start || stop == d) { uncertain = true; continue; }
                    if (stop < d) continue;
                }
                yield return item;
            }
        }

        var names = Current("fullNames").Select(x => Field(x,"value")).Where(x => x.Length != 0).ToArray();
        var seats = Current("addresses").Select(a => new Seat(
            a.TryGetProperty("municipality",out var m) ? Field(m,"value") : "",
            a.TryGetProperty("postalCodes",out var p) && p.ValueKind == JsonValueKind.Array
                ? p.EnumerateArray().Select(x => x.ToString()).ToArray() : [],
            Field(a,"street"),Field(a,"regNumber"),Field(a,"buildingNumber"),Field(a,"buildingIndex"))).ToArray();
        return new(names,seats,uncertain);
    }
}

internal readonly record struct Evidence(char Name, char City, char Postal, char Street, bool SameSeat,
    bool Conflict, bool Uncertain)
{
    internal string Code => $"{Name}{City}{Postal}{Street}{(SameSeat ? 'Y' : '-')}{(Uncertain ? '?' : '-')}";
    private static readonly Regex Words = new(@"\p{L}+|\p{Nd}+", RegexOptions.Compiled);
    private static string Upper(string s) => s.Normalize(NormalizationForm.FormC).ToUpperInvariant();
    private static string Clean(string s) => string.Concat(Upper(s).Where(char.IsLetterOrDigit));
    private static IEnumerable<string> Tokens(string s) => Words.Matches(Upper(s)).Select(x => x.Value);
    internal static string Numbered(string s) => string.Join("|",Tokens(s));

    private static IEnumerable<string> Significant(string s) => Tokens(s).Where(x => x.Length >= 4 &&
        char.IsLetter(x[0]) && x is not ("SPOLOČNOSŤ" or "RUČENÍM" or "OBMEDZENÝM" or "AKCIOVÁ"
        or "DRUŽSTVO" or "KOMANDITNÁ" or "VEREJNÁ" or "OBCHODNÁ"));

    private static char Compare(string value, IEnumerable<string> alternatives)
    {
        char result = '-';
        if (value.Length > 0)
            foreach (var x in alternatives)
            {
                if (x == value) return '+';
                if (x.Length != 0) result = '!';
            }
        return result;
    }

    private static IEnumerable<string> StreetValues(Seat a)
    {
        var house = string.Join(" ",new[] {a.Reg,a.Building,a.Index}.Where(x => x.Length > 0));
        yield return Numbered(a.Street + " " + house);
        // A missing component is not a license to concatenate adjacent numeric tokens.
        if (a.Reg != "" && a.Building != "")
            yield return Numbered($"{a.Street} {a.Building} {a.Index}");
    }

    private static char Union(char old, char next) =>
        old == '+' || next == '+' ? '+' : old == '!' || next == '!' ? '!' : '-';

    public static Evidence Assess(Claim fs, RpoText raw)
    {
        var name = Compare(Clean(fs.Name),raw.Names.Select(Clean));
        string town = Clean(fs.City), post = Clean(fs.Postal), road = Numbered(fs.Street);
        char city = '-', postal = '-', street = '-';
        bool sameSeat = false;
        foreach (var seat in raw.Seats)
        {
            var c = Compare(town,[Clean(seat.City)]);
            var p = Compare(post,seat.Postcodes.Select(Clean));
            var s = Compare(road,StreetValues(seat));
            city = Union(city,c);
            postal = Union(postal,p);
            street = Union(street,s);
            sameSeat |= c == '+' && p == '+' && s == '+';
        }
        bool conflict = name == '!' && (city == '!' && postal == '!' ||
            !Significant(fs.Name).Intersect(raw.Names.SelectMany(Significant)).Any());
        return new(name,city,postal,street,sameSeat,conflict,raw.Uncertain);
    }
}
