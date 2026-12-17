using System.ComponentModel;

namespace Paste;

internal partial class UpdateWindow : Window
{
    private readonly UpdateManager updater;
    private string? renderedNotes;

    public UpdateWindow(UpdateManager updater)
    {
        this.updater = updater;
        InitializeComponent();
        Logo.Source = Appearance.Logo;
        SkipButton.Click += async (_, _) =>
        {
            await updater.SkipCurrentUpdateAsync();
            Close();
        };
        ReleaseLinkButton.Click += (_, _) => updater.OpenReleasePage();
        CancelButton.Click += (_, _) =>
        {
            if (updater.Phase == UpdatePhase.Downloading) updater.CancelDownload();
            else Close();
        };
        InstallButton.Click += async (_, _) =>
        {
            if (updater.CanInstallInPlace(out _))
            {
                await updater.DownloadAndInstallAsync();
            }
            else
            {
                updater.OpenReleasePage();
                Close();
            }
        };
        updater.Changed += Refresh;
        Closed += (_, _) => updater.Changed -= Refresh;
        Refresh();
    }

    protected override void OnClosing(CancelEventArgs e)
    {
        if (updater.Phase == UpdatePhase.Installing)
        {
            e.Cancel = true;
            return;
        }
        base.OnClosing(e);
    }

    private void Refresh()
    {
        var release = updater.CurrentRelease;
        TitleText.Text = release != null ? $"发现新版本 Plio v{release.Version}" : "Plio 软件更新";
        var current = updater.CurrentVersion == "0.0.0" ? "开发版" : $"v{updater.CurrentVersion}";
        MetaText.Text = release != null
            ? $"当前版本 {current}  ·  更新包 {Appearance.Size(release.AssetSize)}"
            : $"当前版本 {current}";

        RenderNotes(release?.Notes);

        var canInstall = updater.CanInstallInPlace(out var eligibilityReason);
        ProgressArea.Visibility = Visibility.Collapsed;
        NoticeText.Visibility = Visibility.Collapsed;

        switch (updater.Phase)
        {
            case UpdatePhase.Downloading:
                ProgressArea.Visibility = Visibility.Visible;
                Progress.IsIndeterminate = updater.TotalBytes <= 0;
                Progress.Value = updater.TotalBytes > 0
                    ? Math.Min(100, updater.DownloadedBytes * 100.0 / updater.TotalBytes)
                    : 0;
                ProgressLabel.Text = "正在下载更新…";
                ProgressValue.Text = $"{Appearance.Size(updater.DownloadedBytes)} / {Appearance.Size(updater.TotalBytes)}";
                SkipButton.Visibility = Visibility.Collapsed;
                ReleaseLinkButton.Visibility = Visibility.Collapsed;
                CancelButton.Content = "取消下载";
                CancelButton.IsEnabled = true;
                InstallButton.Visibility = Visibility.Collapsed;
                break;

            case UpdatePhase.Installing:
                ProgressArea.Visibility = Visibility.Visible;
                Progress.IsIndeterminate = true;
                ProgressLabel.Text = "正在校验并安装更新，完成后将自动重启 Plio…";
                ProgressValue.Text = "";
                SkipButton.Visibility = Visibility.Collapsed;
                ReleaseLinkButton.Visibility = Visibility.Collapsed;
                CancelButton.Visibility = Visibility.Collapsed;
                InstallButton.Visibility = Visibility.Visible;
                InstallButton.Content = "正在安装…";
                InstallButton.IsEnabled = false;
                break;

            case UpdatePhase.Failed:
                NoticeText.Text = updater.ErrorMessage ?? "更新失败，请重试。";
                NoticeText.Foreground = Appearance.Resource("Danger");
                NoticeText.Visibility = Visibility.Visible;
                ShowIdleActions(release, canInstall);
                break;

            default:
                if (!canInstall && !string.IsNullOrEmpty(eligibilityReason))
                {
                    NoticeText.Text = eligibilityReason;
                    NoticeText.Foreground = Appearance.Resource("Muted");
                    NoticeText.Visibility = Visibility.Visible;
                }
                ShowIdleActions(release, canInstall);
                break;
        }
    }

    private void ShowIdleActions(UpdateRelease? release, bool canInstall)
    {
        var hasRelease = release != null;
        SkipButton.Visibility = Visibility.Visible;
        SkipButton.IsEnabled = hasRelease;
        ReleaseLinkButton.Visibility = Visibility.Visible;
        ReleaseLinkButton.IsEnabled = hasRelease;
        CancelButton.Visibility = Visibility.Visible;
        CancelButton.Content = "稍后";
        CancelButton.IsEnabled = true;
        InstallButton.Visibility = Visibility.Visible;
        InstallButton.Content = canInstall ? "下载并安装" : "前往下载页";
        InstallButton.IsEnabled = hasRelease;
    }

    private void RenderNotes(string? notes)
    {
        var text = notes?.Trim() ?? "";
        if (string.Equals(renderedNotes, text, StringComparison.Ordinal)) return;
        renderedNotes = text;
        NotesStack.Children.Clear();
        if (string.IsNullOrEmpty(text))
        {
            NotesStack.Children.Add(new TextBlock
            {
                Text = "此版本包含体验改进与问题修复。",
                Foreground = Appearance.Resource("Muted"),
                FontSize = 13
            });
            return;
        }
        foreach (var raw in text.Replace("\r\n", "\n").Split('\n'))
        {
            var line = raw.Trim();
            if (line.Length == 0)
            {
                NotesStack.Children.Add(new Border { Height = 6 });
            }
            else if (line.StartsWith("### ", StringComparison.Ordinal))
            {
                NotesStack.Children.Add(new TextBlock
                {
                    Text = line[4..],
                    FontWeight = FontWeights.SemiBold,
                    FontSize = 13.5,
                    Margin = new(0, 4, 0, 2),
                    TextWrapping = TextWrapping.Wrap
                });
            }
            else if (line.StartsWith("## ", StringComparison.Ordinal))
            {
                NotesStack.Children.Add(new TextBlock
                {
                    Text = line[3..],
                    FontWeight = FontWeights.SemiBold,
                    FontSize = 14,
                    Margin = new(0, 4, 0, 2),
                    TextWrapping = TextWrapping.Wrap
                });
            }
            else if (line.StartsWith("- ", StringComparison.Ordinal))
            {
                var row = new DockPanel { Margin = new(0, 2, 0, 2) };
                var bullet = new TextBlock
                {
                    Text = "•",
                    Foreground = Appearance.Resource("Muted"),
                    Margin = new(0, 0, 7, 0)
                };
                DockPanel.SetDock(bullet, Dock.Left);
                row.Children.Add(bullet);
                row.Children.Add(new TextBlock
                {
                    Text = StripSimpleMarkdown(line[2..]),
                    FontSize = 13,
                    TextWrapping = TextWrapping.Wrap
                });
                NotesStack.Children.Add(row);
            }
            else
            {
                NotesStack.Children.Add(new TextBlock
                {
                    Text = StripSimpleMarkdown(line),
                    FontSize = 13,
                    Margin = new(0, 2, 0, 2),
                    TextWrapping = TextWrapping.Wrap
                });
            }
        }
    }

    private static string StripSimpleMarkdown(string value) =>
        value.Replace("**", "", StringComparison.Ordinal).Replace("`", "", StringComparison.Ordinal);
}
