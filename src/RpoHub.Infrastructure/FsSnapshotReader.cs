using System.Globalization;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Xml;
using System.Xml.Schema;

namespace RpoHub.Infrastructure;

internal sealed record FsFeed(string Code, string Wrapper, string Root, string[] Fields)
{
    internal string Stem => Wrapper.ToLowerInvariant();

    internal static FsFeed Get(string feed) => feed switch
    {
        "DS_DSRDP" => new("FS_DSRDP", feed, "ZoznamSubjektovRegistrovanychNaDP",
            ["DIC", "ICO", "NAZOV_DS", "OBEC", "PSC", "ULICA_CISLO", "NAZOV_STATU"]),
        "DS_DPHS" => new("FS_DPHS", feed, "ZoznamSubjektovRegistrovanychkDPH",
            ["IC_DPH", "ICO", "NAZOV_DS", "OBEC", "PSC", "ULICA_CISLO", "STAT",
             "DRUH_REG_DPH", "DATUM_REG", "PLAT_DPH_OD", "DATUM_ZMENY_DRUHU_REG"]),
        _ => throw new ArgumentException("Expected DS_DSRDP or DS_DPHS.")
    };
}

// The document remains open between reading the header and streaming the stage.
internal sealed class FsSnapshotReader : IDisposable
{
    private readonly ZipArchive archive;
    private readonly CheckedMember xml;
    private readonly XmlReader reader;
    private readonly FsFeed feed;
    internal DateOnly Date { get; }
    internal byte[] SchemaHash { get; }
    internal byte[] XmlHash { get; private set; } = [];

    internal FsSnapshotReader(Stream input, FsFeed feed)
    {
        this.feed = feed;
        archive = new ZipArchive(input, ZipArchiveMode.Read, leaveOpen: true);
        if (archive.Entries.Count != 2)
            throw new InvalidDataException("Expected exactly one XML and one XSD.");
        ZipArchiveEntry Member(string suffix) => archive.GetEntry(feed.Stem + suffix)
            ?? throw new InvalidDataException("Unexpected ZIP layout.");

        var settings = new XmlReaderSettings { DtdProcessing = DtdProcessing.Prohibit, XmlResolver = null };
        using (var xsd = new CheckedMember(Member(".xsd"), 1024 * 1024))
        using (var schemaReader = XmlReader.Create(xsd, settings))
        {
            var schema = XmlSchema.Read(schemaReader, null) ?? throw new InvalidDataException("Missing XSD.");
            if (schema.Includes.Count != 0 || !string.IsNullOrEmpty(schema.TargetNamespace))
                throw new InvalidDataException("Unsupported external schema or namespace.");
            while (schemaReader.Read()) { }
            SchemaHash = xsd.Finish();
            settings.Schemas.XmlResolver = null;
            settings.Schemas.Add(schema);
            settings.Schemas.Compile();
            if (!settings.Schemas.GlobalElements.Contains(new XmlQualifiedName(feed.Root)))
                throw new InvalidDataException("Wrong schema for FS feed.");
        }
        settings.ValidationType = ValidationType.Schema;
        settings.ValidationFlags = XmlSchemaValidationFlags.None;
        xml = new CheckedMember(Member(".xml"), 2L << 30);
        reader = XmlReader.Create(xml, settings);
        Start(feed.Root);
        RequireElement("DatumAktualizacieZoznamu");
        Date = DateOnly.ParseExact(reader.ReadElementContentAsString(), "ddMMyyyy", CultureInfo.InvariantCulture);
        Start(feed.Wrapper);
    }

    private void RequireElement(string name)
    {
        if (!reader.IsStartElement(name, "") || reader.HasAttributes)
            throw new InvalidDataException($"Expected unqualified {name} without attributes.");
    }

    private void Start(string name)
    {
        RequireElement(name);
        if (reader.IsEmptyElement) throw new InvalidDataException($"Empty {name}.");
        reader.ReadStartElement();
    }

    internal IEnumerable<(byte[] Hash, string Json)> Rows()
    {
        // Canonical v1. Preserve original strings and distinguish absent from present-empty.
        var values = new string?[feed.Fields.Length];
        using var buffer = new MemoryStream(1024);
        using var writer = new Utf8JsonWriter(buffer, new JsonWriterOptions
        {
            Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
        });
        while (reader.MoveToContent() == XmlNodeType.Element)
        {
            RequireElement("ITEM");
            var empty = reader.IsEmptyElement;
            reader.ReadStartElement();
            Array.Clear(values);
            if (!empty)
            {
                while (reader.MoveToContent() == XmlNodeType.Element)
                {
                    var i = Array.IndexOf(feed.Fields, reader.LocalName);
                    if (i < 0 || values[i] != null || reader.NamespaceURI.Length != 0 || reader.HasAttributes)
                        throw new InvalidDataException("Unexpected or duplicate FS field.");
                    values[i] = reader.ReadElementContentAsString();
                }
                reader.ReadEndElement();
            }

            buffer.SetLength(0);
            writer.Reset(buffer);
            writer.WriteStartObject();
            for (var i = 0; i < values.Length; i++)
                if (values[i] is string value) writer.WriteString(feed.Fields[i], value);
            writer.WriteEndObject();
            writer.Flush();
            int length = checked((int)buffer.Length);
            var bytes = buffer.GetBuffer();
            yield return (SHA256.HashData(bytes.AsSpan(0, length)), Encoding.UTF8.GetString(bytes, 0, length));
        }
        reader.ReadEndElement();
        reader.ReadEndElement();
        if (reader.MoveToContent() != XmlNodeType.None) throw new InvalidDataException("Trailing XML content.");
        XmlHash = xml.Finish();
    }

    public void Dispose()
    {
        reader.Dispose();
        xml.Dispose();
        archive.Dispose();
    }

    // ZipArchive on .NET 8 exposes the expected CRC but reading an entry does not verify it.
    private sealed class CheckedMember : Stream
    {
        private readonly Stream input;
        private readonly ZipArchiveEntry entry;
        private readonly IncrementalHash hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        private static readonly uint[] Table = Enumerable.Range(0, 256).Select(i =>
        {
            var value = (uint)i;
            for (int bit = 0; bit < 8; bit++)
                value = (value >> 1) ^ ((value & 1) != 0 ? 0xedb88320u : 0);
            return value;
        }).ToArray();
        private uint crc = uint.MaxValue;
        private long read;

        public CheckedMember(ZipArchiveEntry entry, long maxBytes)
        {
            if (entry.Length <= 0 || entry.Length > maxBytes) throw new InvalidDataException("Invalid member size.");
            this.entry = entry;
            input = entry.Open();
        }

        public override int Read(byte[] buffer, int offset, int count)
        {
            int n = input.Read(buffer, offset, count);
            read += n;
            if (read > entry.Length) throw new InvalidDataException("Unexpected expanded length.");
            hash.AppendData(buffer, offset, n);
            for (int i = offset; i < offset + n; i++)
                crc = Table[(crc ^ buffer[i]) & 255] ^ (crc >> 8);
            return n;
        }

        public byte[] Finish()
        {
            if (read != entry.Length || ~crc != entry.Crc32)
                throw new InvalidDataException("ZIP member length or CRC mismatch.");
            return hash.GetHashAndReset();
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing) { input.Dispose(); hash.Dispose(); }
            base.Dispose(disposing);
        }

        public override bool CanRead => true;
        public override bool CanSeek => false;
        public override bool CanWrite => false;
        public override long Length => entry.Length;
        public override long Position { get => read; set => throw new NotSupportedException(); }
        public override void Flush() { }
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    }
}
