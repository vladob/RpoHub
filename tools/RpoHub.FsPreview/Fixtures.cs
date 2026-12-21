namespace RpoHub.FsPreview;

internal static class Fixtures
{
    internal static void Run()
    {
        var date = new DateOnly(2026,12,20);
        var first = new Entry(date,null,Guid.NewGuid(),123,date,null,false,112,date,null);
        var second = first with {Subject=Guid.NewGuid(), Form=101};
        void Check(bool ok,string description)
        {
            if (!ok) throw new Exception(description);
            Console.WriteLine("PASS " + description);
        }
        Check(Rules.Key("00001234")==1234 && Rules.Key("1234")==-2 && Rules.Key("000012340001")==-2,"Exact eight-digit key");
        Check(RpoIndex.Resolve([first,second],date).Count==2,"Count all subjects before form");
        Check(RpoIndex.Resolve([first,first],date).Count==1,"Count subjects once");
        Check(RpoIndex.Resolve([first,second with {Terminated=date}],date).Hold=="DateBoundary","Last-day competition");
        Check(RpoIndex.Resolve([first with {Start=date.AddDays(1)}],date).Count==0,"Future identifier");
        Check(RpoIndex.Resolve([first with {End=date}],date).Hold=="DateBoundary","Identifier boundary");
        Check(Evidence.Numbered("1/23")!=Evidence.Numbered("12/3"),"Separate number tokens");
        Claim a = new(1,2,1234,"0012345678","Income","","","","Delta trade s.r.o.","Nitra","00100","Park 1/23");
        var single = RpoIndex.Resolve([first],date);
        Seat seat = new("Nitra",["00100"],"Park","1","23","");
        var exact = new RpoText(["DELTA Trade s.r.o."],[seat],false);
        Outcome Decide(Claim row,RpoText raw,params Claim[] extra) =>
            Rules.Decide(row,single,new ClaimSet([row,..extra]),date,Evidence.Assess(row,raw));
        Check(Decide(a,exact).Reason=="Corroborated","Case and punctuation, separate postal text and house components");
        Check(Decide(a,exact with {Seats=[]}).Status=="Reliable","Name without address");
        Check(Decide(a,new([],[],false)).Status=="Limited","No text cannot manufacture corroboration");
        Check(Decide(a,exact with {Names=["Unrelated office"]}).Status=="Conflict","Unrelated name at same seat");
        Check(Decide(a,exact with {Seats=[seat with {City="Elsewhere"}]}).Reason=="Partial","Address change alone");
        Check(Decide(a,exact,a with {Tax="9876543210"}).Reason=="MultipleRegistrations","Competing DIČs");
        Claim member = a with {Tax="SK1234567890",Kind="§4b",Registered="20.12.2026",Payer="20.12.2026"};
        Check(Decide(member,exact,member with {Key=1235}).Status=="Reliable","Shared group VAT");
        Check(Decide(member,exact,member with {Key=1235,Kind="§4"}).Reason=="MixedGroup","Mixed group and individual");
        Check(Decide(member with {Key=-1},exact).Reason=="MissingIco","Anonymous member");
        Check(Decide(member with {Payer="21.12.2026"},exact).Reason=="FutureDate","Future payer start");
        Check(Decide(member with {Kind="§7a",Payer=""},exact).Status=="Reliable","Nonpayer registration");
        var many = RpoIndex.Resolve([first,second],date);
        Check(many.CandidatesJson is not null &&
            many.CandidatesJson == RpoIndex.Resolve([second,first,first],date).CandidatesJson,
            "Candidate order and repeated join rows do not create new evidence");
        Check(many.CandidatesJson != RpoIndex.Resolve([first,second with { Subject=Guid.NewGuid() }],date).CandidatesJson &&
            many.CandidatesJson != RpoIndex.Resolve([first,second with { Raw=124 }],date).CandidatesJson,
            "Candidate replacement and pointer changes preserve evidence at equal counts");
        var good = new Outcome("Reliable","Corroborated");
        var evidence = Evidence.Assess(a,exact);
        Check(PublicationWriter.Project(a,single,good,evidence) &&
            !PublicationWriter.Project(member,single,good,evidence) &&
            !PublicationWriter.Project(a,single with {Row=first with {Warning=true}},good,evidence) &&
            !PublicationWriter.Project(a,single,good,Evidence.Assess(a,exact with {Seats=[]})),
            "Only fully corroborated individual claims without source warning can project");
        Check(Rules.Decide(a,many,new ClaimSet([a]),date,Evidence.Assess(a,exact)).Status=="Ambiguous",
            "RPO-only new competitor defeats a previously corroborated match");
        Check(Rules.Decide(a,single with {Row=first with {Warning=true}},new ClaimSet([a]),date,
            Evidence.Assess(a,exact)).Reason=="RpoWarning","Warning requires review");
        using var doc = System.Text.Json.JsonDocument.Parse("""
            {"fullNames":[{"value":"old","validFrom":"2000-01-01","validTo":"2026-12-20"},
            {"value":"new","validFrom":"2026-12-21"}],"addresses":[{"validFrom":"2025-01-01","validTo":"bad"}]}
            """);
        var parsed = RpoText.Parse(doc.RootElement,date);
        Check(parsed.Uncertain && parsed.Names.Length==0 && parsed.Seats.Length==0,"Raw date boundary, future name and malformed end");
    }
}
