using System.Text.Json;

namespace RpoHub.FsPreview;

internal readonly record struct Entry(DateOnly? Start, DateOnly? End, Guid Subject, long Raw,
    DateOnly? Established, DateOnly? Terminated, bool Warning, int Form, DateOnly? FormStart, DateOnly? FormEnd);

internal readonly record struct Candidate(int Count, Entry Row, string Category, string? Hold,
    string? CandidatesJson = null)
{
    internal bool InScope => Category is "Commercial" or "OtherLegal";
}

// The form join can repeat an identifier. Count each subject once, retaining uncertainty.
internal sealed class RpoIndex
{
    private readonly Dictionary<int,int> heads = new(2300000);
    private readonly List<(Entry Value, int Previous)> nodes = new(2500000);

    public void Add(int key, Entry row)
    {
        nodes.Add((row, heads.GetValueOrDefault(key)));
        heads[key] = nodes.Count;
    }

    private IEnumerable<Entry> Rows(int head)
    {
        for (int i = head; i != 0; i = nodes[i-1].Previous)
            yield return nodes[i-1].Value;
    }

    public Candidate Find(int key, DateOnly d)
    {
        if (!heads.TryGetValue(key, out var head)) return new(0,default,"NoCandidate","NoRpo");
        return Resolve(Rows(head), d);
    }

    internal static Candidate Resolve(IEnumerable<Entry> rows, DateOnly d)
    {
        int count = 0;
        Entry chosen = default;
        bool boundary = false, uncertain = false, currentId = false, ended = false, future = false;
        bool overlap = false, activeIcoEndConflict = false;
        foreach (var subject in rows.GroupBy(x => x.Subject))
        {
            var first = subject.First();
            var active = subject.Where(x => x.Start <= d && (x.End is null || x.End > d)).ToArray();
            currentId |= active.Length != 0;
            if (first.Terminated < first.Established || subject.Any(x => x.End < x.Start))
                uncertain = true;
            if (first.Terminated < d) { ended |= active.Length != 0; continue; }
            if (first.Established > d) { future |= active.Length != 0; continue; }
            if (first.Established is null && active.Length > 0 ||
                active.Length == 0 && subject.Any(x => x.Start is null && !(x.End < d)))
                uncertain = true;
            if (active.Length == 0 && subject.Any(x => x.Start <= d && x.End == d) ||
                active.Length > 0 && first.Terminated == d)
                boundary = true;
            if (active.Length == 0 || first.Established is null || first.Terminated == d) continue;

            ++count;
            var forms = active.Where(x => x.FormStart <= d && (x.FormEnd is null || x.FormEnd > d))
                .Select(x => (x.Form,x.FormStart,x.FormEnd)).Distinct().ToArray();
            overlap |= active.Select(x => (x.Start,x.End)).Distinct().Skip(1).Any();
            activeIcoEndConflict |= active.Any(current =>
                subject.Any(other => other.Start == current.Start && other.End != current.End));
            boundary |= active.Any(x => x.FormStart <= d && x.FormEnd == d);
            uncertain |= active.Any(x => x.FormEnd < x.FormStart || x.FormStart is null && x.Form != 0 && !(x.FormEnd < d));
            chosen = first with { Form = forms.Length == 1 ? forms[0].Form : 0 };
        }

        if (count > 1)
        {
            // Stable ordering makes an equally sized substitution visible without introducing order churn.
            var alternatives = rows.Where(x => x.Start <= d && (x.End is null || x.End > d)
                    && x.Established <= d && (x.Terminated is null || x.Terminated > d))
                .GroupBy(x => (x.Subject,x.Raw)).OrderBy(g => g.Key.Subject).ThenBy(g => g.Key.Raw)
                .Select(g => new {
                    SubjectId = g.Key.Subject, RawId = g.Key.Raw,
                    g.First().Established, g.First().Terminated, g.First().Warning,
                    Identifiers = g.Select(x => new { x.Start,x.End }).Distinct().OrderBy(x => x.Start).ThenBy(x => x.End),
                    Forms = g.Select(x => new { x.Form,x.FormStart,x.FormEnd }).Distinct()
                        .OrderBy(x => x.Form).ThenBy(x => x.FormStart).ThenBy(x => x.FormEnd)
                }).ToArray();
            if (alternatives.Length != count) throw new InvalidDataException("Inconsistent alternative set.");
            return new(count,default,"Multiple","AmbiguousIco",JsonSerializer.Serialize(alternatives));
        }
        string? hold = boundary ? "DateBoundary" :
            activeIcoEndConflict ? "ActiveIcoEndConflict" : uncertain || overlap ? "PeriodConflict" : null;
        if (count == 0) return new(0,default,"NoCandidate",hold ??
            (!currentId ? "HistoricalOrFutureId" : ended ? "Ended" : future ? "FutureEntity" : "NoRpo"));
        var category = chosen.Form switch
        {
            111 or 112 or 113 or 121 or 125 or 205 => "Commercial",
            >=117 and <=120 or >=122 and <=124 or 141 or >=271 and <=273 or 301 or 311 or 321 or 331 or
                333 or 343 or 382 or 701 or 711 or 721 or 741 or 745 or 751 or 801 or 803 or 804 => "OtherLegal",
            0 => "Unclear",
            _ => "Outside"
        };
        return new(1,chosen,category,hold ?? (chosen.Form == 0 ? "UnclearForm" : null));
    }
}
