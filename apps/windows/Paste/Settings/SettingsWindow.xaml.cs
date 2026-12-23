using System.Reflection;
using System.Windows.Automation;
using Microsoft.Win32;

namespace Paste;

internal partial class SettingsWindow : Window
{
    private readonly DesktopHost host;
    private Preferences Prefs => host.Settings;
    private readonly string[] sections = ["通用", "快捷键", "隐私"];
    private int section;
    private bool closed, saving;
    private long statsVersion;
    private Button? recorder;
    private Gesture recording;
    private TextBlock? updateSubtitleText;
    private Button? updateActionButton;
    private readonly DispatcherTimer statsTimer = new() { Interval = TimeSpan.FromMilliseconds(550) };

    public SettingsWindow(DesktopHost host)
    {
        this.host = host;
        InitializeComponent();
        Logo.Source = Appearance.Logo;
        var version = typeof(App).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion;
        Version.Text = version is null or "0.0.0" ? "Plio  ·  Windows" : $"Plio  {version}  ·  Windows";
        string[] glyphs = ["\uE713", "\uE765", "\uE72E"];
        for (int i = 0; i < sections.Length; i++)
        {
            int item = i;
            var content = new StackPanel { Orientation = Orientation.Horizontal };
            content.Children.Add(new TextBlock
            {
                Text = glyphs[item],
                FontFamily = (FontFamily)FindResource("Symbols"),
                FontSize = 16,
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new(0, 0, 12, 0)
            });
            content.Children.Add(new TextBlock { Text = sections[item], VerticalAlignment = VerticalAlignment.Center });
            var radio = new RadioButton
            {
                Content = content,
                GroupName = "Settings",
                Style = (Style)FindResource("SectionNav")
            };
            AutomationProperties.SetName(radio, sections[item]);
            radio.Checked += (_, _) => SelectSection(item);
            Nav.Children.Add(radio);
        }
        ((RadioButton)Nav.Children[0]).IsChecked = true;
        statsTimer.Tick += (_, _) => { statsTimer.Stop(); RefreshStats(); };
        host.HistoryChanged += QueueStats;
        host.Updater.Changed += RefreshUpdateSection;
        Deactivated += (_, _) => CancelRecording();
        Closed += (_, _) =>
        {
            closed = true;
            statsTimer.Stop();
            host.HistoryChanged -= QueueStats;
            host.Updater.Changed -= RefreshUpdateSection;
            CancelRecording();
        };
        RefreshStats();
    }

    private void QueueStats()
    {
        if (!statsTimer.IsEnabled) statsTimer.Start();
    }

    private void RefreshUpdateSection()
    {
        if (closed || section != 0 || updateSubtitleText == null || updateActionButton == null) return;
        ApplyUpdateRowState(updateSubtitleText, updateActionButton);
    }

    private void ApplyUpdateRowState(TextBlock subtitle, Button action)
    {
        var updater = host.Updater;
        subtitle.Text = updater.Phase switch
        {
            UpdatePhase.Checking => "正在检查正式版更新…",
            UpdatePhase.UpToDate => "当前已是最新正式版",
            UpdatePhase.Available when updater.CurrentRelease is { } avail => $"发现新版本 v{avail.Version}，点击查看更新并安装",
            UpdatePhase.Downloading when updater.CurrentRelease is { } dl =>
                $"正在下载 v{dl.Version}（{Appearance.Size(updater.DownloadedBytes)} / {Appearance.Size(updater.TotalBytes)}）…",
            UpdatePhase.Installing when updater.CurrentRelease is { } inst => $"正在准备安装 v{inst.Version}…",
            UpdatePhase.Failed => updater.ErrorMessage ?? "检查更新失败，请稍后重试。",
            _ => updater.AvailableRelease is { } pending
                ? $"发现新版本 v{pending.Version}，点击查看更新并安装"
                : "仅检查正式版发布，不上报设备信息"
        };
        if (updater.AvailableRelease != null)
        {
            action.Content = "查看更新…";
            action.Foreground = Appearance.Resource("Primary");
            action.IsEnabled = true;
        }
        else
        {
            action.Content = updater.Phase == UpdatePhase.Checking ? "检查中…" : "检查更新";
            action.ClearValue(Control.ForegroundProperty);
            action.IsEnabled = updater.Phase != UpdatePhase.Checking;
        }
    }

    private async void RefreshStats()
    {
        var revision = ++statsVersion;
        try
        {
            var stats = await Task.Run(host.Engine.Stats);
            if (!closed && revision == statsVersion)
                Stats.Text = $"{stats.ItemCount:N0} 项  ·  {Appearance.Size(stats.TotalBytes)}";
        }
        catch (Exception) { if (!closed) Stats.Text = "暂时无法读取"; }
    }

    internal void SelectSection(int index)
    {
        if (Nav.Children[index] is RadioButton { IsChecked: false } button)
        {
            button.IsChecked = true;
            return;
        }
        CancelRecording();
        section = index;
        Heading.Text = sections[index];
        ErrorBox.Visibility = Visibility.Collapsed;
        Scroller.ScrollToHome();
        Build();
    }

    private void Build()
    {
        updateSubtitleText = null;
        updateActionButton = null;
        ContentStack.Children.Clear();
        switch (section)
        {
            case 0: General(); break;
            case 1: Shortcuts(); break;
            case 2: Privacy(); break;
        }
    }

    private void Group(string title, params FrameworkElement[] rows)
    {
        var stack = new StackPanel();
        foreach (var row in rows)
        {
            if (stack.Children.Count != 0) stack.Children.Add(new Border { Height = 1, Background = Appearance.Resource("Line") });
            stack.Children.Add(row);
        }
        ContentStack.Children.Add(new TextBlock
        {
            Text = title,
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            Foreground = Appearance.Resource("Muted"),
            Margin = new(3, 6, 0, 8)
        });
        ContentStack.Children.Add(new Border
        {
            Style = (Style)FindResource("Island"),
            Child = stack,
            Margin = new(0, 0, 0, 12),
            Padding = new(15, 2, 15, 2)
        });
    }

    private static DockPanel Row(string title, string? subtitle, FrameworkElement? control)
    {
        var row = new DockPanel { Margin = new(0, 10, 0, 10), MinHeight = 32 };
        if (control != null)
        {
            control.VerticalAlignment = VerticalAlignment.Center;
            control.Margin = new(10, 0, 0, 0);
            AutomationProperties.SetName(control, title);
            DockPanel.SetDock(control, Dock.Right);
            row.Children.Add(control);
        }
        var label = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        label.Children.Add(new TextBlock { Text = title, FontWeight = FontWeights.Medium, TextWrapping = TextWrapping.Wrap });
        if (!string.IsNullOrEmpty(subtitle)) label.Children.Add(new TextBlock
        {
            Text = subtitle,
            FontSize = 12,
            TextWrapping = TextWrapping.Wrap,
            Margin = new(0, 3, 0, 0),
            Foreground = Appearance.Resource("Muted")
        });
        row.Children.Add(label);
        return row;
    }

    private CheckBox Switch(bool value, Func<bool, Task> apply)
    {
        var check = new CheckBox { IsChecked = value, Style = (Style)FindResource("Switch") };
        check.Click += (_, _) => Save(() => apply(check.IsChecked == true));
        return check;
    }

    private static Button Button(string text, Action click)
    {
        var button = new Button { Content = text, MinWidth = 78, Padding = new(13, 6, 13, 6), FontSize = 13 };
        button.Click += (_, _) => click();
        return button;
    }

    private ComboBox Pick<T>(T current, (T Value, string Label)[] options, Func<T, Task> apply)
    {
        var combo = new ComboBox
        {
            MinWidth = 122,
            FontSize = 13,
            ItemsSource = options.Select(o => o.Label).ToArray(),
            SelectedIndex = Array.FindIndex(options, opt => EqualityComparer<T>.Default.Equals(opt.Value, current))
        };
        combo.SelectionChanged += (_, _) =>
        {
            if (combo.SelectedIndex >= 0) Save(() => apply(options[combo.SelectedIndex].Value));
        };
        return combo;
    }

    private async void Save(Func<Task> action, bool rebuild = false)
    {
        if (saving) return;
        saving = true;
        ContentStack.IsEnabled = false;
        ErrorBox.Visibility = Visibility.Collapsed;
        try
        {
            await action();
            if (!closed && rebuild) Build();
        }
        catch (Exception error)
        {
            if (closed) return;
            Build();
            Fail(DesktopHost.Describe(error));
        }
        finally
        {
            saving = false;
            ContentStack.IsEnabled = true;
        }
    }

    private void Fail(string message)
    {
        Error.Text = message;
        ErrorBox.Visibility = Visibility.Visible;
    }

    private void General()
    {
        Group("登录与反馈",
            Row("登录时打开", "随 Windows 启动，在系统托盘运行", Switch(Prefs.LaunchAtLogin, host.SaveLoginAsync)),
            Row("提示音", "复制或粘贴时播放轻柔提示音", Switch(Prefs.SoundEnabled, v => host.SaveAsync(new { sound_enabled = v }))));
        Group("粘贴方式",
            Row("选中卡片后", "按回车或双击时执行的操作", Pick(Prefs.PasteMode,
                [("paste_to_active_app", "粘贴到当前应用"), ("copy_to_clipboard", "复制到剪贴板")],
                v => host.SaveAsync(new { paste_mode = v }))),
            Row("始终以纯文本粘贴", "去掉富文本格式，文件会转换为路径",
                Switch(Prefs.AlwaysPastePlainText, v => host.SaveAsync(new { always_paste_plain_text = v }))),
            Row("加入 Plio Stack 后保持历史面板打开", "自动选中下一张卡片，方便连续加入",
                Switch(Prefs.KeepPanelOpenAfterAddingToStack, v => host.SaveAsync(new { keep_panel_open_after_adding_to_stack = v }))));
        Group("外观",
            Row("主题", null, Pick(host.Windows.Theme, [("system", "跟随系统"), ("light", "浅色"), ("dark", "深色")],
                v => host.SaveWindowsAsync(host.Windows with { Theme = v }))),
            Row("亚克力强度", Appearance.SupportsAcrylic ? "向右调高背景透光度，最左端为实色" :
                "需要 Windows 11 22H2 及以上，并在系统中启用透明效果", AcrylicControl()),
            Row("界面动效", "关闭系统动画或启用高对比度时会自动减少动效",
                Switch(host.Windows.Animations, v => host.SaveWindowsAsync(host.Windows with { Animations = v }))));
        var clear = Button("清空全部历史…", host.ConfirmClear);
        clear.Foreground = Appearance.Resource("Danger");
        Group("历史记录",
            Retention.Control(Prefs.RetentionDays, days => Save(() => host.SaveAsync(new { retention_policy = Retention.Policy(days) }))),
            Row("单条体积上限", "超过上限的图片和文本不会被记录", Pick(Prefs.MaxItemBytes / 1048576,
                [(10L, "10 MB"), (25L, "25 MB"), (50L, "50 MB"), (100L, "100 MB")],
                v => host.SaveAsync(new { max_item_bytes = v * 1048576 }))),
            Row("清空历史", "已固定到分组的卡片会保留", clear));
        var updater = host.Updater;
        var versionTitle = updater.CurrentVersion == "0.0.0" ? "当前版本：开发版" : $"当前版本：v{updater.CurrentVersion}";
        var updateAction = Button("检查更新", () =>
        {
            if (host.Updater.AvailableRelease != null) host.ShowUpdateWindow();
            else _ = host.Updater.CheckAsync(interactive: true);
        });
        var updateRow = Row(versionTitle, "仅检查正式版发布，不上报设备信息", updateAction);
        updateSubtitleText = ((StackPanel)updateRow.Children[1]).Children[1] as TextBlock;
        updateActionButton = updateAction;
        if (updateSubtitleText != null) ApplyUpdateRowState(updateSubtitleText, updateAction);
        Group("软件更新",
            Row("自动检查正式版更新", "定期检查是否有新正式版，发现后在系统托盘与设置中提示",
                Switch(Prefs.AutoCheckUpdates, v => host.SaveAsync(new { auto_check_updates = v }))),
            updateRow);
    }

    private FrameworkElement AcrylicControl()
    {
        var slider = new Slider
        {
            Minimum = 0, Maximum = 100, Value = host.Windows.Acrylic, Width = 118,
            IsEnabled = Appearance.SupportsAcrylic, TickFrequency = 1, IsSnapToTickEnabled = true,
            IsMoveToPointEnabled = true, VerticalAlignment = VerticalAlignment.Center
        };
        AutomationProperties.SetName(slider, "亚克力强度");
        var percent = new TextBlock { Text = $"{slider.Value:0}%", Width = 45, TextAlignment = TextAlignment.Right,
            VerticalAlignment = VerticalAlignment.Center };
        slider.ValueChanged += (_, _) => percent.Text = $"{slider.Value:0}%";
        void Commit()
        {
            int value = (int)Math.Round(slider.Value);
            if (value != host.Windows.Acrylic && !saving)
                Save(() => host.SaveWindowsAsync(host.Windows with { Acrylic = value }));
        }
        slider.LostMouseCapture += (_, _) => Commit();
        slider.AddHandler(Mouse.PreviewMouseUpEvent, new MouseButtonEventHandler((_, _) => Commit()), true);
        slider.KeyUp += (_, _) => Commit();
        slider.LostKeyboardFocus += (_, _) => Commit();
        return new StackPanel { Orientation = Orientation.Horizontal, Children = { slider, percent } };
    }

    private DockPanel ShortcutRow(Gesture action, string name)
    {
        var box = new StackPanel { Orientation = Orientation.Horizontal };
        var history = action == Gesture.History;
        var active = history ? host.HistoryKeys : host.StackKeys;
        var button = new Button { Content = active, MinWidth = 137, FontSize = 13, Padding = new(12, 6, 12, 6) };
        button.Click += (_, _) =>
        {
            if (recorder == button) { CancelRecording(); return; }
            CancelRecording();
            recording = action;
            recorder = button;
            recorder.Content = "按下新组合键…";
            recorder.Focus();
            ErrorBox.Visibility = Visibility.Collapsed;
        };
        button.LostKeyboardFocus += (_, _) => { if (recorder == button) CancelRecording(); };
        box.Children.Add(button);
        var reset = Button("恢复默认", () => Save(() => host.SaveShortcutAsync(action, null), true));
        reset.Margin = new(6, 0, 0, 0);
        box.Children.Add(reset);
        var detail = !host.Registered(action) ? "快捷键未注册，请更换组合" :
            !history ? "面板内加入选中卡片，面板外启动、暂停或继续" :
            active != Prefs.HistoryKeys ? "默认快捷键已占用，正在使用备用键" : "点击组合键可重新录制";
        return Row(name, detail, box);
    }

    private void CancelRecording()
    {
        if (recorder != null) recorder.Content = recording == Gesture.History ? host.HistoryKeys : host.StackKeys;
        recorder = null;
    }

    internal bool CaptureRegisteredKey(Gesture gesture)
    {
        if (recorder == null) return false;
        if (gesture != recording) Fail("另一项操作已使用此快捷键。");
        else CancelRecording();
        return true;
    }

    private void HandleKey(object sender, KeyEventArgs e)
    {
        if (recorder == null)
        {
            if (e.Key == Key.Escape) Close();
            return;
        }
        e.Handled = true;
        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        if (key == Key.Escape) { CancelRecording(); return; }
        if (key is Key.LeftCtrl or Key.RightCtrl or Key.LeftAlt or Key.RightAlt or Key.LWin or Key.RWin or Key.LeftShift or Key.RightShift) return;
        try
        {
            var shortcut = Shortcut.FromKeys(Keyboard.Modifiers, key);
            CancelRecording();
            Save(() => host.SaveShortcutAsync(recording, shortcut.ToString()), true);
        }
        catch (ArgumentException error) { Fail(error.Message); }
    }

    private void Shortcuts()
    {
        Group("全局快捷键", ShortcutRow(Gesture.History, "打开 Plio"), ShortcutRow(Gesture.Stack, "Plio Stack"));
        Group("面板操作",
            Row("快速粘贴", "修饰键加数字 1–9。默认 Ctrl 和 Shift 组合下也可用 Alt 加数字。", Pick(Prefs.QuickPasteModifier,
                [("command", "Ctrl"), ("option", "Alt"), ("control", "Ctrl+Alt")], v => host.SaveAsync(new { quick_paste_modifier = v }))),
            Row("纯文本模式控制键", "按住修饰键，再按回车或双击卡片", Pick(Prefs.PlainTextKey,
                [("shift", "Shift"), ("command", "Ctrl"), ("option", "Alt"), ("control", "Ctrl+Alt")],
                v => host.SaveAsync(new { plain_text_key = v }))));
        Group("Plio Stack",
            Row("逐条粘贴", "仅在队列运行且队首可用时接管", new TextBlock { Text = "Ctrl+V" }),
            Row("全部粘贴", "与全局快捷键重复时，优先执行全局操作", new TextBlock { Text = Shortcut.PasteAll }));
    }

    private void Privacy()
    {
        Group("内容与屏幕",
            Row("忽略保密内容", "遵循 Windows 不记录到历史等隐私标记",
                Switch(Prefs.IgnoreConcealed, v => host.SaveAsync(new { ignore_concealed = v }))),
            Row("忽略临时内容", "跳过标记为临时或仅供应用内部使用的内容",
                Switch(Prefs.IgnoreTransient, v => host.SaveAsync(new { ignore_transient = v }))),
            Row("屏幕共享时显示", "关闭时，向支持此功能的录屏应用隐藏卡片和队列",
                Switch(Prefs.ShowDuringScreenSharing, v => host.SaveAsync(new { show_during_screen_sharing = v }))));
        Group("内容增强",
            Row("搜索图片中的文字", "使用 Windows 本机文字识别。关闭后移除识别索引，保留原图。",
                Switch(Prefs.ImageTextSearch, v => host.SaveAsync(new { image_text_search = v }))),
            Row("生成链接预览", "联网获取复制链接的网页标题、站点图标和预览图",
                Switch(Prefs.LinkPreviews, v => host.SaveAsync(new { link_previews = v }))));
        var appRows = new List<FrameworkElement> { Row("不记录这些应用的复制内容", "按可执行文件名匹配，默认忽略常见密码管理器", Button("选择应用…", ChooseApp)) };
        foreach (var app in Prefs.IgnoredApps)
        {
            var row = new DockPanel { Margin = new(0, 6, 0, 6) };
            var remove = Appearance.Tool("\uE711", $"移除 {app}", () => SaveApps(Prefs.IgnoredApps.Where(id => id != app)));
            remove.Style = (Style)FindResource("IconButton");
            remove.FontSize = 12;
            DockPanel.SetDock(remove, Dock.Right);
            row.Children.Add(remove);
            var logo = new Image { Width = 21, Height = 21, Margin = new(1, 0, 10, 0) };
            row.Children.Add(logo);
            LoadIcon(app, logo);
            row.Children.Add(new TextBlock { Text = app, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis });
            appRows.Add(row);
        }
        Group("忽略应用", [.. appRows]);
    }

    private async void LoadIcon(string app, Image image)
    {
        var icon = await host.Images.LoadAsync(host.Images.Icon(app));
        if (icon != null) image.Source = icon;
        else image.Visibility = Visibility.Collapsed;
    }

    private void ChooseApp()
    {
        var dialog = new OpenFileDialog { Filter = "应用程序 (*.exe)|*.exe", Multiselect = true, Title = "选择忽略的应用" };
        if (dialog.ShowDialog(this) != true) return;
        var apps = new List<string>(Prefs.IgnoredApps);
        foreach (var path in dialog.FileNames)
        {
            var id = Path.GetFileName(path).ToLowerInvariant();
            host.Images.Remember(new(id, Path.GetFileNameWithoutExtension(path), path));
            apps.Add(id);
        }
        SaveApps(apps);
    }

    private void SaveApps(IEnumerable<string> apps) =>
        Save(() => host.SaveAsync(new { ignored_apps = apps.Distinct(StringComparer.OrdinalIgnoreCase).ToArray() }), true);
}
