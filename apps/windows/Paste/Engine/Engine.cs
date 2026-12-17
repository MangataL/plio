using Microsoft.Win32.SafeHandles;
using System.Runtime.InteropServices;
using System.Text.Encodings.Web;
using System.Text.Json;

namespace Paste;

internal sealed class EngineException(string message) : Exception(message);

// SafeHandle keeps the same Rust PasteEngine alive during overlapping reads,
// capture, GC and OCR, even when the desktop client is shutting down.
internal sealed class Engine : SafeHandleZeroOrMinusOneIsInvalid
{
    private const string Library = "paste_windows";
    private static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate bool UpdateProgressNative(ulong downloaded, ulong total, nint userData);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern nint paste_open([MarshalAs(UnmanagedType.LPUTF8Str)] string directory, out nint engine);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern nint paste_call(Engine engine, [MarshalAs(UnmanagedType.LPUTF8Str)] string request,
                                          byte[]? data, nuint size);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern nint paste_download_update(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string request,
        UpdateProgressNative? onProgress,
        nint userData);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern void paste_close(nint engine);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern void paste_free(nint value);

    public string DirectoryPath { get; }

    public Engine(string directory) : base(true)
    {
        DirectoryPath = Path.GetFullPath(directory);
        var result = paste_open(DirectoryPath, out var pointer);
        SetHandle(pointer);
        Read(result);
        if (IsInvalid) throw new EngineException("无法打开历史记录。");
    }

    protected override bool ReleaseHandle()
    {
        paste_close(handle);
        return true;
    }

    private static string Read(nint value)
    {
        if (value == 0) throw new EngineException("剪贴板引擎未返回结果。");
        try
        {
            var json = Marshal.PtrToStringUTF8(value)!;
            if (json.StartsWith("{\"error\":", StringComparison.Ordinal))
            {
                using var response = JsonDocument.Parse(json);
                throw new EngineException(response.RootElement.GetProperty("error").GetString()!);
            }
            return json;
        }
        finally { paste_free(value); }
    }

    private T Call<T>(object command, byte[]? data = null)
    {
        var json = JsonSerializer.Serialize(command, Json);
        var result = Read(paste_call(this, json, data, (nuint)(data?.Length ?? 0)));
        return JsonSerializer.Deserialize<T>(result, Json)!;
    }

    public Captured Capture(Snapshot snapshot) => Call<Captured>(snapshot, snapshot.Data);
    public MonitorState State() => Call<MonitorState>(new { op = "state" });
    public Preferences Save(object patch) => Call<Preferences>(new { op = "settings", patch });
    public MonitorState Pause(long? until) => Call<MonitorState>(new { op = "pause", until });
    public MonitorState Clear() => Call<MonitorState>(new { op = "clear" });
    public StorageStats Stats() => Call<StorageStats>(new { op = "stats" });
    public void Maintain() => Call<object?>(new { op = "maintain" });
    public CardPage Query(SearchFilter search, JsonElement? cursor = null, int limit = 40) =>
        Call<CardPage>(new { op = "query", filter = search.ToRequest(cursor, limit) });
    public SourceApp[] Sources() => Call<SourceApp[]>(new { op = "sources" });
    public Detail Detail(string id, bool omitRich = false) => Call<Detail>(new { op = "detail", id, omitRich });
    public byte[] FirstFrame(byte[] bytes) => Call<byte[]>(new { op = "first_frame" }, bytes);
    public EditableContent Editable(string id) => Call<EditableContent>(new { op = "editable", id });
    public Card Edit(ContentVersion version, string text, byte[]? rtf = null) =>
        Call<Card>(new { op = "edit", version, text }, rtf);
    public Card Rotate(ContentVersion version, int clockwiseQuarters) =>
        Call<Card>(new { op = "rotate", version, clockwiseQuarters });
    public string[] Live(string[] ids) => Call<string[]>(new { op = "live", ids });
    public void Pasted(string[] ids) => Call<object?>(new { op = "pasted", ids });
    public Card Rename(string id, string? title) => Call<Card>(new { op = "rename", id, title });
    public Pinboard[] Boards() => Call<Pinboard[]>(new { op = "boards" });
    public Pinboard CreateBoard(string name, string color, string[] ids) =>
        Call<Pinboard>(new { op = "create_board", name, color, ids });
    public Pinboard UpdateBoard(string id, string? name = null, string? color = null) =>
        Call<Pinboard>(new { op = "update_board", id, name, color });
    public bool DeleteBoard(string id, bool confirmed) => Call<bool>(new { op = "delete_board", id, confirmed });
    public void ReorderBoards(string[] ids) => Call<object?>(new { op = "reorder_boards", ids });
    public bool Batch(string[] ids, object change) => Call<bool>(new { op = "batch", ids, change });
    public OcrJob? NextOcr() => Call<OcrJob?>(new { op = "next_ocr" });
    public bool FinishOcr(OcrJob job, string? text) => Call<bool>(new { op = "finish_ocr", job, text });
    public long MetadataRevision() => Call<long>(new { op = "metadata_revision" });
    public UpdateCheckResult CheckUpdate(string currentVersion, string? manifestUrl = null) =>
        Call<UpdateCheckResult>(new { op = "check_update", current_version = currentVersion, manifest_url = manifestUrl });

    public static string DownloadUpdate(
        UpdateRelease release,
        string destination,
        CancellationToken cancellation,
        Action<long, long>? onProgress = null)
    {
        var payload = JsonSerializer.Serialize(new { release, destination }, Json);
        UpdateProgressNative callback = (downloaded, total, _) =>
        {
            if (cancellation.IsCancellationRequested) return false;
            onProgress?.Invoke((long)Math.Min(downloaded, long.MaxValue), (long)Math.Min(total, long.MaxValue));
            return !cancellation.IsCancellationRequested;
        };
        var result = Read(paste_download_update(payload, callback, 0));
        GC.KeepAlive(callback);
        return JsonSerializer.Deserialize<string>(result, Json)!;
    }

    public string BlobPath(string hash)
    {
        if (hash.Length != 64 || !hash.All(char.IsAsciiHexDigit))
            throw new EngineException("无效的图片标识。");
        return Path.Combine(DirectoryPath, "blobs", hash[..2], hash);
    }
}
