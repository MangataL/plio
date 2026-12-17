using System.Diagnostics;
using System.Reflection;

namespace Paste;

internal enum UpdatePhase
{
    Idle,
    Checking,
    UpToDate,
    Available,
    Downloading,
    Installing,
    Failed
}

internal interface IUpdateBackend
{
    UpdateCheckResult Check(string currentVersion, string? manifestUrl);
    string Download(UpdateRelease release, string destination, CancellationToken cancellation, Action<long, long> onProgress);
}

internal sealed class NativeUpdateBackend(Engine engine) : IUpdateBackend
{
    public UpdateCheckResult Check(string currentVersion, string? manifestUrl) =>
        engine.CheckUpdate(currentVersion, manifestUrl);

    public string Download(UpdateRelease release, string destination, CancellationToken cancellation, Action<long, long> onProgress) =>
        Engine.DownloadUpdate(release, destination, cancellation, onProgress);
}

internal static class WindowsAppInstaller
{
    public static void CleanupPreviousArtifacts(string? executablePath)
    {
        if (string.IsNullOrWhiteSpace(executablePath)) return;
        foreach (var suffix in new[] { ".old", ".update.exe" })
        {
            var candidate = executablePath + suffix;
            try
            {
                if (File.Exists(candidate)) File.Delete(candidate);
            }
            catch (Exception) { }
        }
    }

    public static bool CanInstallInPlace(string? executablePath, out string? reason)
    {
        if (string.IsNullOrWhiteSpace(executablePath) || !File.Exists(executablePath) ||
            !executablePath.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
        {
            reason = "当前无法定位正在运行的 Plio 可执行文件，请前往发布页手动下载替换。";
            return false;
        }
        var directory = Path.GetDirectoryName(executablePath);
        if (string.IsNullOrEmpty(directory))
        {
            reason = "当前程序路径不支持自动替换，请前往发布页手动下载。";
            return false;
        }
        var probe = Path.Combine(directory, $".plio-write-probe-{Guid.NewGuid():N}.tmp");
        try
        {
            using (File.Create(probe)) { }
            File.Delete(probe);
            reason = null;
            return true;
        }
        catch (Exception)
        {
            reason = "当前安装目录没有写入权限（例如 Program Files），请前往发布页手动下载替换。";
            return false;
        }
    }

    public static void VerifyStagedExecutable(string stagedPath, string expectedVersion)
    {
        var actual = FileVersionInfo.GetVersionInfo(stagedPath).ProductVersion;
        if (!string.Equals(actual, expectedVersion, StringComparison.Ordinal))
            throw new InvalidOperationException($"更新包版本（{actual ?? "未知"}）与目标版本（{expectedVersion}）不一致，已取消安装。");
    }

    public static void SwapAndRelaunch(
        string currentExecutablePath,
        string stagedPath,
        IReadOnlyList<string> relaunchArgs,
        Action<string, IReadOnlyList<string>>? launcher = null)
    {
        var backupPath = currentExecutablePath + ".old";
        if (File.Exists(backupPath)) File.Delete(backupPath);
        File.Move(currentExecutablePath, backupPath);
        try
        {
            File.Move(stagedPath, currentExecutablePath);
        }
        catch
        {
            try
            {
                if (!File.Exists(currentExecutablePath) && File.Exists(backupPath))
                    File.Move(backupPath, currentExecutablePath);
            }
            catch (Exception) { }
            throw;
        }

        try
        {
            if (launcher != null)
            {
                launcher(currentExecutablePath, relaunchArgs);
            }
            else
            {
                var start = new ProcessStartInfo(currentExecutablePath) { UseShellExecute = false };
                foreach (var arg in relaunchArgs) start.ArgumentList.Add(arg);
                Process.Start(start);
            }
        }
        catch
        {
            try
            {
                if (File.Exists(currentExecutablePath)) File.Move(currentExecutablePath, stagedPath, overwrite: true);
                if (File.Exists(backupPath)) File.Move(backupPath, currentExecutablePath);
            }
            catch (Exception) { }
            throw;
        }
    }
}

internal sealed class UpdateManager : IDisposable
{
    private readonly IUpdateBackend backend;
    private readonly Func<string?, Task> persistSkippedVersion;
    private readonly Action<string> openExternalUrl;
    private readonly Action<string, string> verifyExecutable;
    private readonly Action<string, string, IReadOnlyList<string>> swapAndRelaunch;
    private readonly string? executablePath;
    private readonly string? manifestUrlOverride;
    private readonly IReadOnlyList<string> relaunchArgs;
    private readonly DispatcherTimer timer = new();
    private CancellationTokenSource? downloadCts;
    private string? activeStagedPath;
    private bool disposed;

    public string CurrentVersion { get; }
    public UpdatePhase Phase { get; private set; } = UpdatePhase.Idle;
    public UpdateRelease? AvailableRelease { get; private set; }
    public UpdateRelease? CurrentRelease => activeRelease ?? AvailableRelease;
    public long DownloadedBytes { get; private set; }
    public long TotalBytes { get; private set; }
    public string? ErrorMessage { get; private set; }
    public bool AutoCheckEnabled { get; private set; }
    public string? SkippedVersion { get; private set; }

    private UpdateRelease? activeRelease;

    public event Action? Changed;
    public event Action<UpdateRelease?>? AvailabilityChanged;
    public event Action? PresentUpdateWindowRequested;
    public event Action<UpdatePhase, string?>? InteractiveCheckFinished;
    public Func<bool> ConfirmInstall { get; set; } = () => true;
    public Action PrepareForRelaunch { get; set; } = () => { };
    public Action ShutdownForUpdate { get; set; } = () => Application.Current?.Shutdown();

    public UpdateManager(
        IUpdateBackend backend,
        Func<string?, Task> persistSkippedVersion,
        bool autoCheckEnabled = true,
        string? skippedVersion = null,
        string? currentVersion = null,
        string? executablePath = null,
        string? manifestUrlOverride = null,
        IReadOnlyList<string>? relaunchArgs = null,
        Action<string>? openExternalUrl = null,
        Action<string, string>? verifyExecutable = null,
        Action<string, string, IReadOnlyList<string>>? swapAndRelaunch = null)
    {
        this.backend = backend;
        this.persistSkippedVersion = persistSkippedVersion;
        AutoCheckEnabled = autoCheckEnabled;
        SkippedVersion = skippedVersion;
        CurrentVersion = currentVersion ?? ReadBundledVersion();
        this.executablePath = executablePath ?? Environment.ProcessPath;
        this.manifestUrlOverride = manifestUrlOverride;
        this.relaunchArgs = relaunchArgs ?? ["--background"];
        this.openExternalUrl = openExternalUrl ?? OpenUrlDefault;
        this.verifyExecutable = verifyExecutable ?? WindowsAppInstaller.VerifyStagedExecutable;
        this.swapAndRelaunch = swapAndRelaunch ?? ((exe, staged, args) => WindowsAppInstaller.SwapAndRelaunch(exe, staged, args));
        timer.Tick += async (_, _) =>
        {
            timer.Stop();
            await CheckAsync(interactive: false);
            if (!disposed && AutoCheckEnabled)
            {
                timer.Interval = TimeSpan.FromHours(24);
                timer.Start();
            }
        };
    }

    public static string ReadBundledVersion()
    {
        var version = typeof(App).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion;
        return string.IsNullOrWhiteSpace(version) ? "0.0.0" : version;
    }

    public bool CanInstallInPlace(out string? reason) =>
        WindowsAppInstaller.CanInstallInPlace(executablePath, out reason);

    private bool ShouldScheduleAutomaticChecks
    {
        get
        {
            if (!AutoCheckEnabled) return false;
            if (!string.IsNullOrWhiteSpace(manifestUrlOverride)) return true;
            if (!string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("PLIO_UPDATE_MANIFEST_URL"))) return true;
            return !string.Equals(CurrentVersion, "0.0.0", StringComparison.Ordinal);
        }
    }

    public void Start()
    {
        if (disposed || !ShouldScheduleAutomaticChecks) return;
        timer.Stop();
        timer.Interval = TimeSpan.FromSeconds(15);
        timer.Start();
    }

    public void ApplySettings(bool autoCheck, string? skippedVersion)
    {
        SkippedVersion = skippedVersion;
        if (AvailableRelease != null && string.Equals(AvailableRelease.Version, skippedVersion, StringComparison.Ordinal))
        {
            SetAvailableRelease(null);
            if (Phase == UpdatePhase.Available)
            {
                Phase = UpdatePhase.Idle;
                activeRelease = null;
            }
            Changed?.Invoke();
        }
        if (AutoCheckEnabled == autoCheck) return;
        AutoCheckEnabled = autoCheck;
        if (autoCheck) Start();
        else timer.Stop();
    }

    public async Task CheckAsync(bool interactive)
    {
        if (disposed) return;
        if (Phase is UpdatePhase.Downloading or UpdatePhase.Installing)
        {
            if (interactive) PresentUpdateWindowRequested?.Invoke();
            return;
        }
        if (Phase == UpdatePhase.Checking) return;

        Phase = UpdatePhase.Checking;
        ErrorMessage = null;
        Changed?.Invoke();

        try
        {
            var result = await Task.Run(() => backend.Check(CurrentVersion, manifestUrlOverride));
            if (disposed) return;

            if (string.Equals(result.Status, "update_available", StringComparison.Ordinal) && result.Release != null)
            {
                var release = result.Release;
                if (!interactive && string.Equals(release.Version, SkippedVersion, StringComparison.Ordinal))
                {
                    SetAvailableRelease(null);
                    activeRelease = null;
                    Phase = UpdatePhase.Idle;
                    Changed?.Invoke();
                    return;
                }
                activeRelease = release;
                SetAvailableRelease(release);
                Phase = UpdatePhase.Available;
                Changed?.Invoke();
                if (interactive) PresentUpdateWindowRequested?.Invoke();
                return;
            }

            activeRelease = null;
            SetAvailableRelease(null);
            Phase = interactive ? UpdatePhase.UpToDate : UpdatePhase.Idle;
            Changed?.Invoke();
            if (interactive) InteractiveCheckFinished?.Invoke(Phase, null);
        }
        catch (Exception error)
        {
            if (disposed) return;
            Trace.WriteLine($"Update check failed: {error.Message}");
            if (interactive)
            {
                ErrorMessage = UserMessage(error, duringDownload: false);
                Phase = UpdatePhase.Failed;
                Changed?.Invoke();
                InteractiveCheckFinished?.Invoke(Phase, ErrorMessage);
            }
            else
            {
                Phase = AvailableRelease != null ? UpdatePhase.Available : UpdatePhase.Idle;
                Changed?.Invoke();
            }
        }
    }

    public async Task DownloadAndInstallAsync()
    {
        if (disposed) return;
        var release = CurrentRelease;
        if (release == null) return;
        if (!CanInstallInPlace(out _))
        {
            OpenReleasePage(release);
            return;
        }
        if (!ConfirmInstall()) return;

        downloadCts?.Cancel();
        downloadCts?.Dispose();
        var cts = new CancellationTokenSource();
        downloadCts = cts;

        var targetExe = executablePath!;
        var stagedPath = targetExe + ".update.exe";
        activeStagedPath = stagedPath;
        activeRelease = release;
        DownloadedBytes = 0;
        TotalBytes = release.AssetSize;
        ErrorMessage = null;
        Phase = UpdatePhase.Downloading;
        Changed?.Invoke();

        var dispatcher = Application.Current?.Dispatcher;
        try
        {
            await Task.Run(() =>
            {
                backend.Download(release, stagedPath, cts.Token, (downloaded, total) =>
                {
                    void Report()
                    {
                        if (disposed || Phase != UpdatePhase.Downloading) return;
                        DownloadedBytes = downloaded;
                        TotalBytes = total;
                        Changed?.Invoke();
                    }
                    if (dispatcher != null && !dispatcher.CheckAccess())
                        dispatcher.BeginInvoke(Report);
                    else
                        Report();
                });
            }, cts.Token);

            if (disposed || cts.IsCancellationRequested)
            {
                CleanupFile(stagedPath);
                return;
            }

            Phase = UpdatePhase.Installing;
            Changed?.Invoke();

            await Task.Run(() => verifyExecutable(stagedPath, release.Version));
            if (disposed || cts.IsCancellationRequested)
            {
                CleanupFile(stagedPath);
                return;
            }

            PrepareForRelaunch();
            swapAndRelaunch(targetExe, stagedPath, relaunchArgs);
            ShutdownForUpdate();
        }
        catch (Exception error)
        {
            CleanupFile(stagedPath);
            if (disposed) return;
            if (cts.IsCancellationRequested || error is OperationCanceledException ||
                error.Message.Contains("update cancelled", StringComparison.OrdinalIgnoreCase))
            {
                Phase = UpdatePhase.Available;
                ErrorMessage = null;
            }
            else
            {
                Trace.WriteLine($"Update install failed: {error.Message}");
                Phase = UpdatePhase.Failed;
                ErrorMessage = UserMessage(error, duringDownload: true);
            }
            Changed?.Invoke();
        }
        finally
        {
            if (downloadCts == cts) downloadCts = null;
            cts.Dispose();
        }
    }

    public void CancelDownload()
    {
        downloadCts?.Cancel();
        CleanupFile(activeStagedPath);
        if (CurrentRelease != null)
        {
            Phase = UpdatePhase.Available;
            ErrorMessage = null;
        }
        else
        {
            Phase = UpdatePhase.Idle;
        }
        Changed?.Invoke();
    }

    public async Task SkipCurrentUpdateAsync()
    {
        var release = CurrentRelease;
        if (release == null) return;
        try
        {
            await persistSkippedVersion(release.Version);
            SkippedVersion = release.Version;
            activeRelease = null;
            SetAvailableRelease(null);
            Phase = UpdatePhase.Idle;
            ErrorMessage = null;
            Changed?.Invoke();
        }
        catch (Exception error)
        {
            Trace.WriteLine($"Failed to persist skipped update version: {error.Message}");
        }
    }

    public void OpenReleasePage(UpdateRelease? release = null)
    {
        var target = release ?? CurrentRelease;
        if (target == null || string.IsNullOrWhiteSpace(target.ReleaseUrl)) return;
        openExternalUrl(target.ReleaseUrl);
    }

    private void SetAvailableRelease(UpdateRelease? release)
    {
        if (Equals(AvailableRelease, release)) return;
        AvailableRelease = release;
        AvailabilityChanged?.Invoke(release);
    }

    private static void OpenUrlDefault(string url)
    {
        try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }); }
        catch (Exception) { }
    }

    private static void CleanupFile(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return;
        try { if (File.Exists(path)) File.Delete(path); }
        catch (Exception) { }
    }

    public static string UserMessage(Exception error, bool duringDownload)
    {
        if (error is InvalidOperationException) return error.Message;
        var lower = error.Message.ToLowerInvariant();
        if (lower.Contains("signature")) return "更新清单签名校验失败，已取消更新。";
        if (lower.Contains("sha-256") || lower.Contains("size mismatch") || lower.Contains("incomplete"))
            return "安装包完整性校验失败，请重新下载。";
        if (lower.Contains("http 404")) return "暂未找到正式版更新清单，请稍后再试。";
        return duringDownload
            ? "下载或安装更新失败，请检查网络连接后重试。"
            : "检查更新失败，请检查网络连接后稍后重试。";
    }

    public void Dispose()
    {
        disposed = true;
        timer.Stop();
        downloadCts?.Cancel();
        downloadCts?.Dispose();
        downloadCts = null;
    }
}
