using System.Text.Json;
using System.Text.Json.Serialization;

namespace Paste;

internal record Preferences(
    JsonElement RetentionPolicy, long MaxItemBytes, string[] IgnoredApps,
    bool LinkPreviews, bool ImageTextSearch, bool SoundEnabled, bool LaunchAtLogin,
    string? Shortcut, string? StackShortcut, string PasteMode, bool AlwaysPastePlainText,
    string QuickPasteModifier, string PlainTextKey, bool IgnoreConcealed,
    bool IgnoreTransient, bool ShowDuringScreenSharing, bool IgnoredAppsInitialized,
    bool AutoCheckUpdates = true, string? SkippedUpdateVersion = null,
    bool KeepPanelOpenAfterAddingToStack = false)
{
    public const string DefaultHistory = "Ctrl+Shift+V";
    public const string DefaultStack = "Ctrl+Shift+C";
    public string HistoryKeys => Shortcut ?? DefaultHistory;
    public string StackKeys => StackShortcut ?? DefaultStack;
    public bool CopyOnly => PasteMode == "copy_to_clipboard";
    public int RetentionDays => RetentionPolicy.ValueKind == JsonValueKind.Object
        ? RetentionPolicy.GetProperty("CustomDays").GetProperty("days").GetInt32()
        : RetentionPolicy.GetString() switch
        {
            "Hours24" => 1,
            "Days7" => 7,
            "Days365" => 365,
            "Forever" => 366,
            _ => 30
        };

    // The shared engine's enum names follow the original macOS UI.
    public static ModifierKeys Modifier(string value) => value switch
    {
        "shift" => ModifierKeys.Shift,
        "option" => ModifierKeys.Alt,
        "control" => ModifierKeys.Control | ModifierKeys.Alt,
        _ => ModifierKeys.Control
    };

    public bool AllowAltQuickPaste => QuickPasteModifier == "command" && PlainTextKey == "shift";

    public (bool Quick, bool Plain) Shortcuts(ModifierKeys keys)
    {
        var quick = Modifier(QuickPasteModifier);
        var plain = Modifier(PlainTextKey);
        // Keep Ctrl+digit and accept the Windows Alt shortcut in the default
        // configuration. Never shadow a customized Alt or Ctrl+Alt binding.
        if (AllowAltQuickPaste && keys.HasFlag(ModifierKeys.Alt)) quick = ModifierKeys.Alt;
        bool combined = keys != quick && keys == (quick | plain);
        return (keys == quick || combined, keys == plain || combined);
    }

    public static string KeyName(string value) => value switch
    {
        "shift" => "Shift",
        "option" => "Alt",
        "control" => "Ctrl+Alt",
        _ => "Ctrl"
    };
}

internal record MonitorState(Preferences Settings, bool Paused, long ImageTextRevision, long ClearGeneration);
internal record StorageStats(long ItemCount, long TotalBytes);
internal record Pinboard(string Id, string Name, string Color, long Position, int ItemCount);
internal record SourceApp(string Id, string Name, int Count);
internal record FileImage(string BlobPath, long Offset, int Length, string Format);
internal record FileRef(string Path, bool Exists, FileImage? Image = null)
{
    public bool Available => Exists || Image != null;
    public string Status => Exists ? "存在" : Image != null ? "已保存图片" : "已失效";
}
internal record ColorInfo(string Hex, int[] Rgba, double[] Hsl)
{
    // JSON materializes fresh arrays on each page. Compare their values so
    // refreshing unrelated metadata never rebinds an unchanged color card.
    public virtual bool Equals(ColorInfo? other) => other != null && Hex == other.Hex &&
        Rgba.AsSpan().SequenceEqual(other.Rgba) && Hsl.AsSpan().SequenceEqual(other.Hsl);
    public override int GetHashCode() => StringComparer.Ordinal.GetHashCode(Hex);
    public string RgbLabel => $"RGB({Rgba[0]}, {Rgba[1]}, {Rgba[2]})";
    public string HslLabel => $"HSL({Hsl[0]:0}°, {Hsl[1]:P0}, {Hsl[2]:P0})";
    public Color Swatch => Color.FromArgb((byte)Rgba[3], (byte)Rgba[0], (byte)Rgba[1], (byte)Rgba[2]);
    public Brush Ink => Rgba[0] * .299 + Rgba[1] * .587 + Rgba[2] * .114 > 155 ? Brushes.Black : Brushes.White;
}

internal record CardMetadata(
    int Characters, int Lines, string? RichFormat, int Width, int Height, string? Format,
    int Count, string? FirstName, string? Domain, string? Path, string? Title, string? FaviconBlobHash, ColorInfo? Color);

internal record Card(
    string Id, string? CustomTitle, string[] PinboardIds, bool InHistory,
    string Kind, string PreviewText, CardMetadata Metadata, string? ThumbnailPath,
    string SourceAppId, string SourceAppName, long ByteSize, long CreatedAt, long UpdatedAt, long ContentRevision = 0)
{
    public static readonly Dictionary<string, string> Kinds = new()
    {
        ["text"] = "文本",
        ["image"] = "图片",
        ["files"] = "文件",
        ["link"] = "链接",
        ["color"] = "颜色"
    };

    public string Title => CustomTitle ?? Kinds[Kind];
    public bool IsText => Kind is "text" or "link" or "color";
    public bool CanEdit => Kind is "text" or "link" or "image";
    public string Subtitle => Kind switch
    {
        "image" => $"{Metadata.Width} × {Metadata.Height}  ·  {Metadata.Format?.ToUpperInvariant()}",
        "files" => Metadata.Count > 1 ? $"共 {Metadata.Count} 个项目" : "本地文件",
        "link" => LinkDisplay.Domain(Metadata.Domain),
        "color" => Metadata.Color!.Hex,
        _ => $"{Metadata.Characters:N0} 个字符"
    };

    public string RelativeTime
    {
        get
        {
            var at = DateTimeOffset.FromUnixTimeMilliseconds(UpdatedAt).ToLocalTime();
            var age = DateTimeOffset.Now - at;
            if (age.TotalMinutes < 1) return "刚刚";
            if (age.TotalHours < 1) return $"{(int)age.TotalMinutes} 分钟前";
            if (age.TotalDays < 1) return $"{(int)age.TotalHours} 小时前";
            if (age.TotalDays < 7) return $"{(int)age.TotalDays} 天前";
            return at.ToString(at.Year == DateTime.Now.Year ? "M 月 d 日" : "yyyy/M/d");
        }
    }
}

internal record ContentVersion(string Id, long Revision, long ClearGeneration);
internal record EditableContent(ContentVersion Version, Detail Detail);
internal record Detail(
    string Kind, string? Text, string? RichFormat, byte[]? Rich, string? Path,
    int Width, int Height, string? Format, FileRef[]? Files, string? Title, ColorInfo? Color,
    string? FaviconBlobHash = null);

internal record Snapshot(
    long Generation, string SourceAppId, string SourceAppName, string? Text,
    string? RichFormat, string[] Files, bool Concealed, bool Transient,
    [property: JsonIgnore] byte[]? Data)
{
    public string Op => "capture";
}

internal record Captured(Card? Card, string? Ignored, bool Inserted);
internal record CardPage(Card[] Items, JsonElement? NextCursor, string[] TitleOnlyHitIds);
internal record OcrJob(string Id, string BlobHash, long ItemGeneration, long ClearGeneration, long SettingsGeneration, bool Retry);
internal record UpdateRelease(
    string Version, string Tag, string PublishedAt, string ReleaseUrl, string Notes,
    string AssetName, string AssetUrl, string AssetSha256, long AssetSize);
internal record UpdateCheckResult(string Status, UpdateRelease? Release);

internal record SearchFilter(string? BoardId = null, bool Searching = false, string? Query = null,
                             string[]? Types = null, string[]? Apps = null)
{
    public object ToRequest(JsonElement? cursor, int limit) => new
    {
        scope = new { kind = BoardId != null ? "pinboard" : Searching ? "all" : "history", id = BoardId },
        query = Query,
        kinds = Types ?? [],
        source_app_ids = Apps ?? [],
        cursor,
        limit
    };
}
