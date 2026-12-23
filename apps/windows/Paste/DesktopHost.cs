using System.Diagnostics;

namespace Paste;

internal sealed class DesktopHost : IDisposable
{
    private readonly Hotkeys keys = new();
    private readonly CaptureMonitor monitor;
    private readonly ImageTextWorker recognition;
    private readonly DispatcherTimer maintenance = new() { Interval = TimeSpan.FromSeconds(5) };
    private readonly DispatcherTimer expiry = new() { Interval = TimeSpan.FromSeconds(1) };
    private readonly DispatcherTimer completed = new() { Interval = TimeSpan.FromSeconds(5) };
    private readonly SemaphoreSlim settingsLock = new(1);
    private StackWindow? stackWindow;
    private SettingsWindow? settings;
    private UpdateWindow? updateWindow;
    private Toast? toast;
    private bool disposed, clearing, started;
    private StackPhase previousPhase;

    public Engine Engine { get; }
    public ImageCache Images { get; }
    public UpdateManager Updater { get; }
    public MonitorState State { get; private set; }
    public Preferences Settings => State.Settings;
    public WindowPreferences Windows { get; private set; }
    public string HistoryKeys => keys.Binding(Gesture.History) ?? Settings.HistoryKeys;
    public string StackKeys => keys.Binding(Gesture.Stack) ?? Settings.StackKeys;
    public StackSession Stack { get; } = new();
    public Delivery Delivery { get; }
    public HistoryWindow? Panel { get; private set; }
    internal Tray? StatusIcon { get; private set; }
    public bool AutomaticStack => keys.Has(Gesture.Next);
    public bool StackKeyConflict { get; private set; }
    public bool HasPasteAll => keys.Has(Gesture.All);
    public bool Registered(Gesture action) => keys.Has(action);
    public bool Clearing => clearing;
    public event Action? HistoryChanged;

    public DesktopHost(Engine engine, IReadOnlyList<string>? relaunchArgs = null, Action? prepareForUpdateRelaunch = null)
    {
        Engine = engine;
        Windows = WindowPreferences.Load(engine.DirectoryPath);
        Appearance.Configure(Windows);
        Images = new(engine);
        State = engine.State();
        if (!Settings.IgnoredAppsInitialized)
        {
            string[] defaults = ["1password.exe", "bitwarden.exe", "keepass.exe", "keepassxc.exe",
                                  "enpass.exe", "dashlane.exe", "protonpass.exe", "keeper.exe", "nordpass.exe"];
            var apps = Settings.IgnoredApps.Union(defaults, StringComparer.OrdinalIgnoreCase).ToArray();
            State = State with { Settings = engine.Save(new { ignored_apps = apps, ignored_apps_initialized = true }) };
        }
        Updater = new(
            new NativeUpdateBackend(engine),
            version => SaveAsync(new { skipped_update_version = version }),
            autoCheckEnabled: Settings.AutoCheckUpdates,
            skippedVersion: Settings.SkippedUpdateVersion,
            relaunchArgs: relaunchArgs);
        Updater.AvailabilityChanged += _ => StatusIcon?.Update();
        Updater.PresentUpdateWindowRequested += ShowUpdateWindow;
        Updater.InteractiveCheckFinished += OnInteractiveUpdateCheckFinished;
        Updater.ConfirmInstall = ConfirmUpdateInstall;
        Updater.PrepareForRelaunch = prepareForUpdateRelaunch ?? Dispose;
        monitor = new(engine, () => State, Stack);
        Delivery = new(engine, keys, monitor, () => State);
        recognition = new(engine);
        recognition.Unavailable += Notice;
        recognition.Updated += () => Panel?.Refresh();
        Delivery.Finished += UpdateStackKeys;
        Delivery.Pasted += () => StatusIcon?.Play(true);
        monitor.Captured += (card, source, inserted) =>
        {
            Images.Remember(source);
            StatusIcon?.Play();
            Panel?.Refresh(arrival: card.Id, inserted: inserted);
            if (card.Kind == "image") recognition.Wake(State);
            HistoryChanged?.Invoke();
        };
        Stack.Changed += StackChanged;
        completed.Tick += (_, _) =>
        {
            completed.Stop();
            if (Stack.Phase == StackPhase.Completed) DismissStack();
        };
        keys.Invoked += OnGesture;
        expiry.Tick += CheckPause;
        maintenance.Tick += Maintain;
    }

    public void Start()
    {
        started = true;
        keys.ClipboardChanged += monitor.Changed;
        monitor.Invalidate();
        var warnings = new List<string>();
        foreach (var (action, value) in new[] { (Gesture.History, Settings.HistoryKeys), (Gesture.Stack, Settings.StackKeys) })
        {
            try
            {
                if (keys.Register(action, Shortcut.Parse(value))) continue;
                if (action == Gesture.History && Settings.Shortcut == null && TryBackupHistory())
                {
                    warnings.Add($"{value} 已占用，本次使用 {HistoryKeys} 打开历史");
                    continue;
                }
            }
            catch (ArgumentException) { }
            warnings.Add($"{value} 无法注册，请在托盘设置中更换快捷键");
        }
        StatusIcon = new(this);
        if (warnings.Count != 0) Notice(string.Join("\n", warnings));
        if (State.Paused) expiry.Start();
        recognition.Wake(State);
        maintenance.Start();
        Updater.Start();
    }

    private bool TryBackupHistory()
    {
        foreach (var value in new[] { "Ctrl+Alt+V", "Ctrl+Shift+Space" })
            if (Settings.StackKeys != value && keys.Register(Gesture.History, Shortcut.Parse(value))) return true;
        return false;
    }

    private void OnGesture(Gesture gesture)
    {
        if (disposed || clearing) return;
        if (settings?.CaptureRegisteredKey(gesture) == true) return;
        switch (gesture)
        {
            case Gesture.History: TogglePanel(); break;
            case Gesture.Stack:
                if (Panel?.IsPresented == true) Panel.AddToStack();
                else ToggleStack();
                break;
            case Gesture.Next: SendStack(false); break;
            case Gesture.All: SendStack(true); break;
        }
    }

    public void TogglePanel()
    {
        if (Panel?.FocusDraft() == true) return;
        if (Panel?.IsPresented == true) Panel.Dismiss(animate: true);
        else ShowPanel();
    }

    public void ShowPanel() => ShowPanel(PasteTarget.Current());

    internal void ShowPanel(PasteTarget target)
    {
        if (disposed || clearing) return;
        if (Panel?.IsPresented == true) { if (!Panel.FocusDraft()) Panel.Activate(); return; }
        Panel ??= new(this);
        Panel.Present(target);
        UpdateStackKeys();
    }

    public void ShowSettings()
    {
        if (disposed || clearing) return;
        Panel?.DismissForMenu();
        if (settings == null)
        {
            settings = new(this);
            settings.Closed += (_, _) => { settings = null; UpdateStackKeys(); };
            settings.Activated += (_, _) => UpdateStackKeys();
            settings.Deactivated += (_, _) => UpdateStackKeys();
        }
        Appearance.Apply();
        settings.Show();
        settings.WindowState = WindowState.Normal;
        settings.Activate();
        Native.SetForegroundWindow(Native.Handle(settings));
    }

    public void ShowUpdateWindow()
    {
        if (disposed) return;
        Panel?.DismissForMenu();
        if (updateWindow == null)
        {
            updateWindow = new(Updater);
            updateWindow.Closed += (_, _) => updateWindow = null;
        }
        Appearance.Apply();
        updateWindow.Show();
        updateWindow.WindowState = WindowState.Normal;
        updateWindow.Activate();
        Native.SetForegroundWindow(Native.Handle(updateWindow));
    }

    public async void CheckForUpdates()
    {
        if (disposed) return;
        if (Updater.AvailableRelease != null)
        {
            ShowUpdateWindow();
            return;
        }
        await Updater.CheckAsync(interactive: true);
    }

    private void OnInteractiveUpdateCheckFinished(UpdatePhase phase, string? error)
    {
        if (disposed || settings?.IsVisible == true) return;
        if (phase == UpdatePhase.UpToDate)
        {
            var versionLabel = Updater.CurrentVersion == "0.0.0" ? "开发版" : $"v{Updater.CurrentVersion}";
            MessageBox.Show($"Plio {versionLabel} 已是最新正式版。", "Plio",
                MessageBoxButton.OK, MessageBoxImage.Information);
        }
        else if (phase == UpdatePhase.Failed && !string.IsNullOrEmpty(error))
        {
            MessageBox.Show(error, "Plio", MessageBoxButton.OK, MessageBoxImage.Warning);
        }
    }

    private bool ConfirmUpdateInstall()
    {
        if (Stack.Phase == StackPhase.Closed) return true;
        return MessageBox.Show(
            "当前正在使用 Plio Stack，安装更新将结束本次队列并重启 Plio。是否继续？",
            "Plio", MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No) == MessageBoxResult.Yes;
    }

    public void ToggleStack()
    {
        if (clearing) return;
        if (State.Paused && !Stack.Running) { Notice("记录已暂停，请先恢复记录。"); return; }
        monitor.Changed(); // Sample any outstanding copy before defining a new session boundary.
        Stack.Toggle();
    }

    public bool AddToStack(Card[] cards)
    {
        if (cards.Length == 0 || clearing) return false;
        monitor.Changed();
        Stack.Add(cards);
        if (State.Paused) Stack.Pause("记录已暂停");
        return true;
    }

    private bool closingStack;
    internal void DismissStack()
    {
        closingStack = true;
        try { Stack.End(); }
        finally { closingStack = false; }
    }

    private void StackChanged()
    {
        if (disposed) return;
        if (previousPhase != Stack.Phase)
        {
            previousPhase = Stack.Phase;
            StatusIcon?.Update();
            completed.Stop();
            if (Stack.Phase == StackPhase.Completed) completed.Start();
        }
        RegisterStackKeys();
        if (Stack.Phase == StackPhase.Closed) stackWindow?.Dismiss(closingStack);
        else
        {
            stackWindow ??= new(this);
            stackWindow.Render();
        }
    }

    public void UpdateStackKeys()
    {
        var prior = (AutomaticStack, StackKeyConflict);
        RegisterStackKeys();
        if (prior != (AutomaticStack, StackKeyConflict) && stackWindow?.IsVisible == true) stackWindow.Render();
    }

    private void RegisterStackKeys()
    {
        if (disposed) return;
        var enabled = started && !clearing && !State.Paused && !Settings.CopyOnly &&
            Panel?.IsPresented != true && settings?.IsActive != true && Stack.CanSend;
        if (!enabled)
        {
            StackKeyConflict = false;
            keys.Remove(Gesture.Next);
            keys.Remove(Gesture.All);
            return;
        }
        var next = keys.Register(Gesture.Next, new(ModifierKeys.Control, Key.V));
        StackKeyConflict = !next;
        if (next && Stack.CanSendAll && HistoryKeys != Shortcut.PasteAll && StackKeys != Shortcut.PasteAll)
            keys.Register(Gesture.All, Shortcut.Parse(Shortcut.PasteAll));
        else keys.Remove(Gesture.All);
    }

    public async void SendStack(bool all, bool manual = false, bool retry = false)
    {
        if (State.Paused || clearing || Delivery.Busy) return;
        var target = PasteTarget.Current();
        var request = Stack.Begin(all, manual || Settings.CopyOnly, retry);
        if (request == null) return;
        try
        {
            var result = await Delivery.SendAsync(request.Ids, request.Plain, request.Manual, target,
                () => !disposed && !clearing && Stack.Request == request);
            if (result != DeliveryResult.Sent) StatusIcon?.Play();
            Stack.Complete(request, result, result is DeliveryResult.Sent or DeliveryResult.Copied ? null : "已复制，请手动粘贴");
        }
        catch (OperationCanceledException) { Stack.Complete(request, null); }
        catch (Exception error) { Stack.Complete(request, null, Describe(error)); }
    }

    public async Task<DeliveryResult> SendPanelAsync(string[] ids, bool plain, bool copy,
                                                    PasteTarget target, Func<bool> current, Action dismiss, ModifierKeys quickKeys)
    {
        var result = await Delivery.SendAsync(ids, plain, copy, target, current, dismiss, quickKeys);
        if (result != DeliveryResult.Sent)
        {
            StatusIcon?.Play();
            Notice(result switch
            {
                DeliveryResult.Copied => "已复制到剪贴板",
                DeliveryResult.TargetChanged => "输入位置已改变，已复制，请按 Ctrl+V 粘贴",
                DeliveryResult.FocusTimeout => "原窗口未恢复焦点，已复制，请按 Ctrl+V 粘贴",
                DeliveryResult.ShortcutHeld => "已复制，请松开快捷键后按 Ctrl+V 粘贴",
                DeliveryResult.InputFailed => "未能发送粘贴按键，已复制，请按 Ctrl+V 粘贴",
                _ => "未找到原输入位置，已复制，请按 Ctrl+V 粘贴"
            });
        }
        return result;
    }

    public async Task SaveWindowsAsync(WindowPreferences value)
    {
        await settingsLock.WaitAsync();
        try
        {
            value = value with { PanelHeight = Windows.PanelHeight };
            await value.SaveAsync(Engine.DirectoryPath);
            if (disposed) return;
            Windows = value;
            Appearance.Configure(value);
            Panel?.RefreshAppearance();
            stackWindow?.RefreshAppearance();
            if (toast != null) Appearance.Backdrop(toast);
        }
        finally { settingsLock.Release(); }
    }

    internal async Task SavePanelHeightAsync(int height)
    {
        await settingsLock.WaitAsync();
        try
        {
            if (disposed || Windows.PanelHeight == height) return;
            var next = Windows with { PanelHeight = height };
            await next.SaveAsync(Engine.DirectoryPath);
            Windows = next;
        }
        catch (Exception error) { if (!disposed) Notice(Describe(error)); }
        finally { settingsLock.Release(); }
    }

    public async Task SaveAsync(object patch)
    {
        await settingsLock.WaitAsync();
        try
        {
            var before = Settings;
            var updated = await Task.Run(() => Engine.Save(patch));
            if (disposed) return;
            State = State with { Settings = updated };
            if (before.IgnoreConcealed != updated.IgnoreConcealed || before.IgnoreTransient != updated.IgnoreTransient ||
                before.MaxItemBytes != updated.MaxItemBytes || !before.IgnoredApps.SequenceEqual(updated.IgnoredApps))
                monitor.Invalidate();
            if (before.ImageTextSearch != updated.ImageTextSearch)
            {
                recognition.Wake(State);
                Panel?.Refresh();
            }
            if (before.RetentionDays != updated.RetentionDays) Maintain(this, EventArgs.Empty);
            Updater.ApplySettings(updated.AutoCheckUpdates, updated.SkippedUpdateVersion);
            ApplyState();
        }
        finally { settingsLock.Release(); }
    }

    public async Task SaveShortcutAsync(Gesture action, string? value)
    {
        var history = action == Gesture.History;
        var prior = keys.Binding(action);
        var other = history ? StackKeys : HistoryKeys;
        var desired = Shortcut.Parse(value ?? (history ? Preferences.DefaultHistory : Preferences.DefaultStack));
        if (desired == Shortcut.Parse(other)) throw new ArgumentException("另一项操作已使用此快捷键。");
        if (desired.ToString() == Shortcut.PasteAll) keys.Remove(Gesture.All);
        if (!keys.Register(action, desired) && !(history && value == null && TryBackupHistory()))
        {
            UpdateStackKeys();
            throw new InvalidOperationException("快捷键已被占用，请换一个组合。");
        }
        try
        {
            if (history) await SaveAsync(new { shortcut = value });
            else await SaveAsync(new { stack_shortcut = value });
        }
        catch
        {
            if (prior == null) keys.Remove(action);
            else keys.Register(action, Shortcut.Parse(prior));
            UpdateStackKeys();
            throw;
        }
    }

    public async Task SaveLoginAsync(bool enabled)
    {
        var previous = LoginItem.Current();
        LoginItem.Set(enabled ? $"\"{Environment.ProcessPath}\" --background --data-dir \"{Engine.DirectoryPath}\"" : null);
        try { await SaveAsync(new { launch_at_login = enabled }); }
        catch { LoginItem.Set(previous); throw; }
    }

    public async void Pause(int? minutes)
    {
        long? until = minutes switch
        {
            null => null,
            0 => long.MaxValue,
            _ => DateTimeOffset.UtcNow.AddMinutes(minutes.Value).ToUnixTimeMilliseconds()
        };
        try
        {
            var result = await Task.Run(() => Engine.Pause(until));
            ReflectPause(result.Paused);
        }
        catch (Exception error) { Notice(Describe(error)); }
    }

    private async void CheckPause(object? sender, EventArgs args)
    {
        expiry.Stop();
        try
        {
            if (State.Paused && !(await Task.Run(Engine.State)).Paused) ReflectPause(false);
        }
        catch (Exception error) { Trace.WriteLine(error.GetType().Name); }
        finally { if (!disposed && State.Paused) expiry.Start(); }
    }

    private void ReflectPause(bool paused)
    {
        if (disposed) return;
        State = State with { Paused = paused };
        monitor.Invalidate();
        if (paused) { expiry.Start(); Stack.Pause("记录已暂停"); }
        else expiry.Stop();
        recognition.Wake(State);
        ApplyState();
    }

    private void ApplyState()
    {
        StatusIcon?.Update();
        UpdateStackKeys();
        Panel?.ApplySettings();
        if (stackWindow?.IsVisible == true) stackWindow.Render();
    }

    public async void ConfirmClear() => await ClearAsync(message =>
        MessageBox.Show(message, "Plio", MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No)
            == MessageBoxResult.Yes);

    internal async Task ClearAsync(Func<string, bool> confirm, bool keepPanel = false)
    {
        if (disposed || clearing) return;
        // A native confirmation dialog pumps messages. Block re-entry and
        // release the Stack hotkeys before it is shown, including on cancel.
        clearing = true;
        bool confirmed = false;
        try
        {
            if (!keepPanel) Panel?.DismissForMenu();
            UpdateStackKeys();
            var stackNote = Stack.Phase == StackPhase.Closed ? "" : "\n本次 Plio Stack 和撤销记录也会清除。";
            if (!confirm("清空全部剪贴板历史？\n已固定到分组的卡片会保留。此操作无法撤销。" + stackNote)
                || disposed) return;
            confirmed = true;
            monitor.Invalidate();
            keys.ClipboardChanged -= monitor.Changed;
            Stack.End();
            recognition.Dispose();
            Images.Clear();
            await settingsLock.WaitAsync();
            try { State = await Task.Run(Engine.Clear); }
            finally { settingsLock.Release(); }
            Notice("已清空历史，分组已保留");
        }
        catch (Exception error)
        {
            // Compaction may fail after the clear transaction has committed.
            try { State = await Task.Run(Engine.State); } catch (EngineException) { }
            Notice(Describe(error));
        }
        finally
        {
            clearing = false;
            if (!disposed)
            {
                if (confirmed)
                {
                    monitor.Invalidate();
                    if (started) keys.ClipboardChanged += monitor.Changed;
                    recognition.Wake(State);
                    HistoryEdited();
                }
                UpdateStackKeys();
            }
        }
    }

    private async void Maintain(object? sender, EventArgs args)
    {
        maintenance.Stop();
        try
        {
            await Task.Run(() => { Engine.Maintain(); ClipboardPayload.RemoveExpired(); });
            if (!disposed) { HistoryEdited(); recognition.Wake(State); }
        }
        catch (Exception error) { Trace.WriteLine($"Maintenance failed ({error.GetType().Name})"); }
        finally
        {
            maintenance.Interval = TimeSpan.FromHours(1);
            if (!disposed && started) maintenance.Start();
        }
    }

    internal void ContentSaved(Card saved)
    {
        if (disposed || clearing) return;
        Stack.ApplyEdit(saved);
        if (saved.Kind == "image") recognition.Wake(State);
        HistoryEdited();
    }

    public async void HistoryEdited()
    {
        Panel?.Refresh();
        HistoryChanged?.Invoke();
        var entries = Stack.References();
        if (entries.Length == 0) return;
        try
        {
            var live = await Task.Run(() => Engine.Live(entries.Select(e => e.Card!.Id).ToArray()));
            Stack.Reconcile(entries, [.. live]);
        }
        catch (Exception error) { Notice(Describe(error)); }
    }

    public static string Describe(Exception error) => error switch
    {
        EngineException { Message: "item not found" } => "此项已失效，请重新选择。",
        EngineException app => app.Message.Replace("invalid input: ", ""),
        FileNotFoundException => "文件不存在，请检查原文件是否已移动。",
        UnauthorizedAccessException => "没有权限访问此文件。",
        _ => error.Message
    };

    public void Notice(string message)
    {
        if (!disposed) (toast ??= new Toast()).Present(message, Panel);
    }

    internal void PanelResized(HistoryWindow panel)
    {
        if (toast?.IsVisible == true) toast.Position(panel);
    }

    public void Dispose()
    {
        disposed = true;
        Updater.Dispose();
        if (updateWindow?.IsVisible == true) updateWindow.Close();
        updateWindow = null;
        maintenance.Stop();
        expiry.Stop();
        completed.Stop();
        monitor.Invalidate();
        recognition.Dispose();
        Stack.End();
        StatusIcon?.Dispose();
        keys.Dispose();
        Engine.Dispose();
    }
}
