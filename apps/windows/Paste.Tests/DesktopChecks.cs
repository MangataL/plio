using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace Paste.Tests;

internal static partial class Program
{
    private static string? evidence;

    private static void Pump(int milliseconds = 70)
    {
        var frame = new DispatcherFrame();
        var timer = new DispatcherTimer(DispatcherPriority.Background) { Interval = TimeSpan.FromMilliseconds(milliseconds) };
        timer.Tick += (_, _) => { timer.Stop(); frame.Continue = false; };
        timer.Start();
        Dispatcher.PushFrame(frame);
    }

    private static void Until(Func<bool> success, string reason, int timeout = 5000)
    {
        var start = Stopwatch.GetTimestamp();
        while (!success() && Stopwatch.GetElapsedTime(start).TotalMilliseconds < timeout) Pump(20);
        Check(success(), reason);
    }

    private static void Picture(FrameworkElement view, string name)
    {
        if (evidence == null) return;
        view.UpdateLayout();
        var bmp = new RenderTargetBitmap((int)Math.Ceiling(view.ActualWidth * 1.5), (int)Math.Ceiling(view.ActualHeight * 1.5),
                                         144, 144, PixelFormats.Pbgra32);
        bmp.Render(view);
        File.WriteAllBytes(Path.Combine(evidence, name + ".png"), Images.Encode(bmp, new PngBitmapEncoder()));
    }

    private static void RaiseKey(Window window, Key key)
    {
        var args = new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(window)!, Environment.TickCount, key)
        { RoutedEvent = Keyboard.PreviewKeyDownEvent };
        window.RaiseEvent(args);
    }

    private static void KeyPress(Window window, Key key)
    {
        RaiseKey(window, key);
        Pump();
    }

    private static Application InitializeDesktop(string[] args)
    {
        if (Array.IndexOf(args, "--screenshots") is var indexOf && indexOf >= 0)
            evidence = Directory.CreateDirectory(args[indexOf + 1]).FullName;
        RenderOptions.ProcessRenderMode = RenderMode.SoftwareOnly;
        // The real App would start another listener on its first dispatcher
        // turn. Share only its styles and create a single host in a scratch DB.
        var app = new Application
        {
            ShutdownMode = ShutdownMode.OnExplicitShutdown,
#pragma warning disable WPF0001 // Match the ThemeMode set in App.xaml in the test dispatcher.
            ThemeMode = ThemeMode.System,
#pragma warning restore WPF0001
            Resources = new ResourceDictionary { Source = new Uri("/Plio;component/UI/Styles.xaml", UriKind.Relative) }
        };
        SynchronizationContext.SetSynchronizationContext(new DispatcherSynchronizationContext(app.Dispatcher));
        Appearance.Apply();
        Console.WriteLine($"UI    motion={Appearance.Motion}, contrast={SystemParameters.HighContrast}, dark={Appearance.Dark}");
        return app;
    }

    private static void DesktopChecks(string[] args)
    {
        var app = InitializeDesktop(args);
        if (args.Contains("--editor-ui")) { CardRenameChecks(); ContentEditorChecks(); SearchFocusChecks(); return; }
        if (args.Contains("--resize-ui")) { ResizeChecks(); return; }
        using var folder = new Scratch();
        var bundle = Array.IndexOf(args, "--bundle");
        bool webChecked = bundle >= 0 && PrivateDesktop.HostedRunner;
        if (bundle >= 0)
        {
            if (!webChecked)
            {
                using var profile = new Scratch();
                WebChecks(profile.Path);
            }
            BundleChecks(args[bundle + 1], webChecked ? BundleMode.ClipboardOnly : BundleMode.Full);
        }
        var engine = new Engine(folder.Path);
        engine.Save(new { link_previews = false });
        using var host = new DesktopHost(engine);
        if (args.Contains("--history-profile")) { ProfileHistory(host); return; }
        if (args.Contains("--paste-profile"))
        {
            ProfilePaste(host);
            PlainPasteChecks(host);
            return;
        }
        if (args.Contains("--preview-profile")) { ProfilePreview(host); return; }
        if (args.Contains("--preview-ui"))
        {
            PreviewChecks(host);
            if (!webChecked) LinkPreviewChecks(host);
            LinkPresentationChecks(host);
            if (bundle < 0) WebChecks(folder.Path);
            return;
        }
        if (!args.Contains("--motion-frames") && !args.Contains("--stack-ui"))
        {
            CardRenameChecks();
            ContentEditorChecks();
            SearchFocusChecks();
            ResizeChecks();
            Appearance.Configure(host.Windows);
            Appearance.Apply();
        }
        host.Start();
        if (args.Contains("--motion-frames") || args.Contains("--stack-ui")) host.ShowPanel();
        else TrayMenuChecks(host);
        var panel = host.Panel!;
        Until(() => panel.Empty.Visibility == Visibility.Visible, "empty history");
        panel.Width = 1446;
        Pump();
        Check(panel.EmptyTitle.Text.Contains("复制任何内容"), "empty state label");
        Check((Native.GetWindowLongPtrW(Native.Handle(panel), -16) & 0x10000000) != 0, "history window has WS_VISIBLE");
        Picture(panel, "empty");
        var file = Path.Combine(folder.Path, "设计规范.pdf");
        File.WriteAllText(file, "Synthetic sample");
        host.Images.Remember(new("explorer.exe", "文件资源管理器", Path.Combine(Environment.GetFolderPath(
            Environment.SpecialFolder.Windows), "explorer.exe")));
        host.Images.Remember(new("notepad.exe", "记事本", Path.Combine(Environment.SystemDirectory, "notepad.exe")));
        var document = engine.Capture(Sample(engine, "", "explorer.exe") with { Files = [file], SourceAppName = "文件资源管理器" }).Card!;
        var link = engine.Capture(Sample(engine, "https://developer.microsoft.com/windows/", "msedge.exe") with { SourceAppName = "Microsoft Edge" }).Card!;
        var work = engine.Capture(Sample(engine, "本周任务\r\n\r\n整理调研记录\r\n更新设计稿\r\n准备周五演示", "notepad.exe") with { SourceAppName = "记事本" }).Card!;
        var icon = Application.GetResourceStream(new Uri("pack://application:,,,/Plio;component/Assets/Paste.ico"));
        using (icon.Stream)
        {
            var decoder = new IconBitmapDecoder(icon.Stream, BitmapCreateOptions.None, BitmapCacheOption.OnLoad);
            var logo = Images.Encode(decoder.Frames.MaxBy(frame => frame.PixelWidth)!, new PngBitmapEncoder());
            _ = engine.Capture(Sample(engine, "", "design.exe") with { SourceAppName = "设计工具", Data = logo }).Card!;
        }
        var color = engine.Capture(Sample(engine, "#697BF5", "mspaint.exe") with { SourceAppName = "画图" }).Card!;
        var text = engine.Capture(Sample(engine, "周五下午三点，我们在会议室一起过一下新版设计。", "qq.exe") with { SourceAppName = "QQ" }).Card!;
        var board = engine.CreateBoard("工作", "blue", [text.Id, work.Id]);
        engine.CreateBoard("实用链接", "red", [link.Id]);
        engine.CreateBoard("常用", "green", [text.Id, color.Id]);
        panel.Refresh(reset: true);
        Until(() => panel.Deck.Items.Count == 6 && panel.VisibleCards.Count > 0, "display all five kinds");
        Pump(200);
        Check(panel.FocusedCard?.Id == text.Id, "latest selection");
        if (Array.IndexOf(args, "--motion-frames") is var output && output >= 0)
        {
            CaptureMotion(host, args[output + 1], board, color);
            panel.Dismiss();
            panel.Close();
            return;
        }
        BoardMenuChecks(panel, text, color);
        if (args.Contains("--stack-ui"))
        {
            var floating = CheckStack(host, text, work, color);
            ProfileStack(host, floating);
            floating.Close();
            panel.Close();
            return;
        }
        MotionChecks(host, text, color, board);
        SearchChecks(panel);
        BadgeChecks(panel);
        File.Delete(file);
        panel.Refresh();
        Until(() => panel.VisibleCards.Any(view => view.DataContext is Card card && card.Id == document.Id
              && view.Caption.Text.Contains("已失效")), "file card shows unavailable status");
        File.WriteAllText(file, "Synthetic sample");
        panel.Refresh();
        Until(() => panel.VisibleCards.Any(view => view.DataContext is Card card && card.Id == document.Id
              && view.Caption.Text == "本地文件"), "file restored");
        KeyPress(panel, Key.Right);
        Check(panel.FocusedCard?.Id == color.Id, "arrow navigation");
        KeyPress(panel, Key.Space);
        var preview = app.Windows.OfType<PreviewWindow>().Single();
        Check(preview.IsVisible, "preview visible");
        Pump(290);
        Picture(preview, "preview");
        KeyPress(panel, Key.Escape);
        Until(() => !preview.IsVisible && panel.IsVisible, "escape closes preview only");
        panel.SearchBox.Text = "工作";
        Until(() => panel.ShowingSuggestions, "board suggestion");
        KeyPress(panel, Key.Down);
        KeyPress(panel, Key.Enter);
        Until(() => panel.Deck.Items.Count == 2 && panel.ScopeBoard == board.Id, "apply board token");
        panel.SearchBox.Text = "演示";
        Until(() => panel.Deck.Items.Count == 1 && panel.FocusedCard?.Id == work.Id, "search within group");
        Pump(280);
        Picture(panel, "search");
        Check(panel.SearchRow.Opacity > .99 && panel.SearchBox.ActualWidth > 0, "search stays visible after its transition");
        panel.SearchBox.Text = "never-match";
        Until(() => panel.Empty.Visibility == Visibility.Visible && panel.Tokens.Children.Count == 1, "empty search retains tokens");
        Check(panel.EmptyTitle.Text.Contains("工作") && panel.ClearEmptySearch.IsVisible, "empty search names the filtered group");
        Click(panel.ClearEmptySearch);
        Until(() => panel.Deck.Items.Count == 6 && panel.ScopeBoard == null && panel.SearchRow.IsHitTestVisible,
            "empty state button clears filters and stays in search");
        KeyPress(panel, Key.Escape);
        Until(() => panel.Deck.Items.Count == 6 && panel.TabScroll.IsVisible, "return to history");
        var stack = CheckStack(host, text, work, color);
        host.ShowSettings();
        Pump(150);
        var settings = app.Windows.OfType<SettingsWindow>().Single();
        Check(settings.Nav.Children.Count == 3, "Windows settings only contain general, shortcuts and privacy");
        for (int index = 0; index < settings.Nav.Children.Count; index++)
        {
            settings.SelectSection(index);
            Pump();
            Check(settings.ContentStack.Children.Count > 0, "settings page " + index);
            Picture((FrameworkElement)settings.Content, "settings-" + index);
        }
        settings.Close();
        SnipChecks(host);
        CaptureChecks(host);
        DeliveryChecks(host, document, file);
        PlainPasteChecks(host);
        OcrChecks(host);
        NavigationChecks(host);
        SearchOverflowChecks(host);
        PreviewChecks(host);
        if (!webChecked) LinkPreviewChecks(host);
        LinkPresentationChecks(host);
        if (bundle < 0) WebChecks(folder.Path);
        ClearChecks(host);
        panel.Close();
        stack.Close();
        Pump();
    }

    private static StackWindow CheckStack(DesktopHost host, Card text, Card work, Card color)
    {
        var panel = host.Panel!;
        var keep = host.SaveAsync(new { keep_panel_open_after_adding_to_stack = true });
        Until(() => keep.IsCompletedSuccessfully, "enable continuous Stack additions");
        var cards = panel.Deck.Items.OfType<Card>().ToArray();
        panel.Selection.Single(cards[3].Id);
        panel.Selection.Toggle(cards[0].Id);
        panel.AddToStack();
        Check(panel.IsPresented && !panel.Selection.Multiple && panel.FocusedCard == cards[1] &&
              !host.AutomaticStack, "advance from the focused card after a batch");
        RaiseKey(panel, Key.Space);
        var preview = Application.Current.Windows.OfType<PreviewWindow>().Single();
        Check(preview.Pane is { Active: true }, "preview the next Stack card");
        panel.AddToStack();
        Check(preview.Pane is not { Active: true } && panel.IsPresented && panel.FocusedCard == cards[2],
              "retire the old preview before advancing to the next card");
        Check(host.Stack.Entries.Select(e => e.Card?.Id).SequenceEqual(new[] { cards[3].Id, cards[0].Id, cards[1].Id }),
              "consecutive Stack additions keep their order");
        panel.Selection.Single(cards[^1].Id);
        panel.AddToStack();
        Check(panel.IsPresented && panel.FocusedCard == cards[^1], "stop at the last card");
        host.Stack.End();
        var close = host.SaveAsync(new { keep_panel_open_after_adding_to_stack = false });
        Until(() => close.IsCompletedSuccessfully, "restore closing after Stack additions");
        panel.Selection.Single(text.Id);
        panel.Selection.Toggle(work.Id);
        panel.AddToStack();
        Pump(200);
        var stack = Application.Current.Windows.OfType<StackWindow>().Single();
        Check(!panel.IsVisible && stack.IsVisible && stack.Rows.Children.Count == 2, "selected history to Stack");
        Check((Native.GetWindowLongPtrW(Native.Handle(stack), -20) & 0x08000000) != 0, "Stack never activates");
        Pump(240);
        Picture(stack, "stack");
        StackMenuChecks(host, stack);
        StackMotionChecks(host, stack, color);
        host.Stack.End();
        Check(!stack.IsVisible, "end hides Stack");
        StackPresentationChecks(host, stack, text, color);
        return stack;
    }
}
