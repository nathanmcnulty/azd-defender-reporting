using System;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;

namespace AzdValidation;

// The locked generator's split-assets layout. Only these paths can receive a bearer.
// Compare the list with hosted-assets.json before any requests.
public sealed class HostedReport
{
    public const string DirectoryName = "VulnerabilityDashboard.Hosted.assets";
    public static string[] Required => new[] {
        "runtime/dashboard.css", "runtime/dashboard.js", "runtime/pako.js",
        "vendor/chart.js", "data/summary.json", "data/payload.json.gz"
    };

    public int RowCount { get; private init; }
    public int DeviceCount { get; private init; }
    public int CveCount { get; private init; }
    public string PayloadSha256 { get; private init; }
    public string ReportSha256 { get; private init; }

    private const int MiB = 1024 * 1024;
    private static readonly JsonDocumentOptions Options = new() { MaxDepth = 32, AllowDuplicateProperties = false };
    private static string Hash(byte[] bytes) => Convert.ToHexStringLower(SHA256.HashData(bytes));

    public static int Limit(string path) => path switch {
        "" => MiB,
        "data/summary.json" => 2 * MiB,
        "data/payload.json.gz" => 8 * MiB,
        _ => 4 * MiB
    };

    public static byte[] Read(Stream input, int limit, CancellationToken deadline)
    {
        using var output = new MemoryStream();
        var buffer = new byte[16384];
        while (true) {
            deadline.ThrowIfCancellationRequested();
            int count = input.ReadAsync(buffer.AsMemory(), deadline).AsTask().GetAwaiter().GetResult();
            if (count == 0) break;
            if (output.Length + count > limit) throw new InvalidDataException();
            output.Write(buffer, 0, count);
        }
        if (output.Length == 0) throw new InvalidDataException();
        return output.ToArray();
    }

    private static void CheckHtml(byte[] bytes)
    {
        string html = new UTF8Encoding(false, true).GetString(bytes);
        const string marker = "<script id=\"dashboardConfig\" type=\"application/json\">";
        int start = html.IndexOf(marker, StringComparison.Ordinal);
        if (start < 0 || start != html.LastIndexOf(marker, StringComparison.Ordinal) ||
            !html.Contains("id=\"dashboardMain\"") ||
            html.Contains("The dashboard has not been generated yet") ||
            html.Contains("<base", StringComparison.OrdinalIgnoreCase) ||
            !html.Contains($"<link rel=\"stylesheet\" href=\"{DirectoryName}/runtime/dashboard.css\">") ||
            !html.Contains($"<script src=\"{DirectoryName}/runtime/pako.js\"></script>") ||
            !html.Contains($"<script src=\"{DirectoryName}/runtime/dashboard.js\"></script>"))
            throw new InvalidDataException();

        start += marker.Length;
        int end = html.IndexOf("</script>", start, StringComparison.Ordinal);
        using var config = JsonDocument.Parse(html[start..end], Options);
        var root = config.RootElement;
        if (root.GetProperty("deliveryMode").GetString() != "split-assets" ||
            root.GetProperty("hostedAssetLayout").GetString() != "grouped-v1" ||
            root.GetProperty("chartJsUrl").GetString() != DirectoryName + "/vendor/chart.js" ||
            root.GetProperty("payloadSummaryUrl").GetString() != DirectoryName + "/data/summary.json" ||
            root.GetProperty("payloadUrl").GetString() != DirectoryName + "/data/payload.json.gz")
            throw new InvalidDataException();
    }

    private static void CheckIndex(JsonElement index, int length)
    {
        if ((uint)index.GetInt32() >= (uint)length) throw new InvalidDataException();
    }

    private static int CountRows(JsonElement root, int devices, int cves)
    {
        var rows = root.GetProperty("vulns");
        switch (root.GetProperty("vulnsFormat").GetString()) {
            case "columns-v1":
                int count = rows.GetProperty("d").GetArrayLength();
                foreach (string name in new[] { "s", "v", "f", "l", "ua", "u", "dp", "rp" })
                    if (!rows.TryGetProperty(name, out _)) throw new InvalidDataException();
                foreach (var column in rows.EnumerateObject())
                    if (column.Value.GetArrayLength() != count) throw new InvalidDataException();
                foreach (var index in rows.GetProperty("d").EnumerateArray()) CheckIndex(index, devices);
                foreach (var index in rows.GetProperty("c").EnumerateArray()) CheckIndex(index, cves);
                return count;
            case "rows-v1":
                foreach (var row in rows.EnumerateArray()) {
                    if (row.GetArrayLength() < 10) throw new InvalidDataException();
                    CheckIndex(row[0], devices);
                    CheckIndex(row[1], cves);
                }
                return rows.GetArrayLength();
            default: throw new InvalidDataException();
        }
    }

    public static HostedReport Measure(Dictionary<string, byte[]> files, string origin, string compute,
                                       string commit, CancellationToken deadline)
    {
        // Fixed order and named paths bind even same-sized runtime replacements and stale summaries.
        var manifest = new StringBuilder($"hosted-v1\n{commit}\n{compute}\n{origin}/\n");
        foreach (var path in Required.Prepend("")) {
            var bytes = files[path];
            if (bytes.Length == 0 || bytes.Length > Limit(path)) throw new InvalidDataException();
            manifest.Append(path == "" ? "/" : "/" + DirectoryName + "/" + path)
                    .Append(' ').Append(Hash(bytes)).Append('\n');
        }
        CheckHtml(files[""]);
        byte[] compressed = files["data/payload.json.gz"];
        using var gzip = new GZipStream(new MemoryStream(compressed), CompressionMode.Decompress);
        byte[] decoded = Read(gzip, 32 * MiB, deadline);
        if (BinaryPrimitives.ReadUInt32LittleEndian(compressed.AsSpan(compressed.Length - 4)) != decoded.Length)
            throw new InvalidDataException();
        using var payload = JsonDocument.Parse(decoded, Options);
        using var summary = JsonDocument.Parse(files["data/summary.json"], Options);
        var lookups = payload.RootElement.GetProperty("lookups");
        int devices = lookups.GetProperty("devices").GetArrayLength();
        int cves = lookups.GetProperty("cves").GetArrayLength();
        int rows = CountRows(payload.RootElement, devices, cves);
        var meta = summary.RootElement.GetProperty("meta");
        string digest = Hash(compressed);
        if (rows == 0 || summary.RootElement.GetProperty("version").GetInt32() != 1 ||
            meta.GetProperty("payloadSha256").GetString() != digest ||
            meta.GetProperty("vulnCount").GetInt32() != rows ||
            meta.GetProperty("deviceCount").GetInt32() != devices ||
            meta.GetProperty("cveCount").GetInt32() != cves ||
            summary.RootElement.GetProperty("filterCatalog").GetProperty("devices").GetArrayLength() != devices)
            throw new InvalidDataException();
        deadline.ThrowIfCancellationRequested();
        return new HostedReport {
            RowCount = rows, DeviceCount = devices, CveCount = cves, PayloadSha256 = digest,
            ReportSha256 = Hash(Encoding.UTF8.GetBytes(manifest.ToString()))
        };
    }

    // The independent, private generator sidecar is never requested over HTTP.
    public void CheckNormalized(byte[] sidecar)
    {
        using var validation = JsonDocument.Parse(sidecar, Options);
        var root = validation.RootElement;
        if (root.GetProperty("Version").GetString() != "dashboard-validation-sidecar-v1" ||
            !root.GetProperty("DashboardPayloadMatchesNormalizedPayload").GetBoolean() ||
            root.GetProperty("PayloadSha256").GetString() != PayloadSha256 ||
            root.GetProperty("DashboardPayloadSha256").GetString() != PayloadSha256 ||
            root.GetProperty("PayloadRowCount").GetInt32() != RowCount ||
            root.GetProperty("DashboardPayloadRowCount").GetInt32() != RowCount ||
            root.GetProperty("DeviceCount").GetInt32() != DeviceCount ||
            root.GetProperty("CveCount").GetInt32() != CveCount)
            throw new InvalidDataException();
    }
}
