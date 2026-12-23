using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using DrawingPoint = System.Drawing.Point;

namespace Paste.Tests;

internal static partial class Program
{
    private static MenuItem Command(ItemsControl menu, string name) =>
        menu.Items.OfType<MenuItem>().Single(i => i.Header as string == name);

    private static T Part<T>(MenuItem item, string name) where T : FrameworkElement =>
        (T)item.Template.FindName(name, item) ?? throw new InvalidOperationException($"Missing {name} on {item.Header}");

    private static T? FindVisual<T>(DependencyObject? root, string? name = null) where T : FrameworkElement
    {
        if (root is T match && (name == null || match.Name == name)) return match;
        if (root == null) return null;
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
            if (FindVisual<T>(VisualTreeHelper.GetChild(root, i), name) is { } child) return child;
        return null;
    }

    private static void MenuKey(UIElement item, Key key)
    {
        item.RaiseEvent(new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(item)!,
            Environment.TickCount, key) { RoutedEvent = Keyboard.KeyDownEvent });
        Pump(120);
    }

    private static FrameworkElement OpenChild(MenuItem parent)
    {
        // A noninteractive window station cannot acquire native mouse capture
        // or keyboard focus on a WPF Popup. Exercise its real MenuItem state.
        var popup = Part<Popup>(parent, "PART_Popup");
        parent.IsSubmenuOpen = true;
        Pump(160);
        Until(() => popup.IsOpen && popup.Child.IsVisible, "submenu rendered");
        var child = (FrameworkElement)popup.Child;
        var outer = FindVisual<Border>(ItemsControl.ItemsControlFromItemContainer(parent), "Surface")!;
        var inner = FindVisual<Border>(child, "Surface")!;
        var a = outer.PointToScreen(new());
        var b = inner.PointToScreen(new());
        Check((Part<FrameworkElement>(parent, "Arrow").RenderTransform.Value.M11 < 0) == (b.X < a.X),
            "chevron follows the popup direction");
        var gap = a.X < b.X ? b.X - outer.PointToScreen(new(outer.ActualWidth, 0)).X :
            a.X - inner.PointToScreen(new(inner.ActualWidth, 0)).X;
        Check(Math.Abs(gap) <= 2 * VisualTreeHelper.GetDpi(parent).DpiScaleX, "submenu is adjacent on either side");
        return child;
    }

    // Popups are separate HWNDs. Render their WPF trees at the measured positions
    // instead of reading any pixels from the interactive desktop.
    private static void PictureMenu(ContextMenu menu, FrameworkElement child, string name)
    {
        if (evidence == null) return;
        var dpi = VisualTreeHelper.GetDpi(menu).DpiScaleX;
        var offset = (child.PointToScreen(new()) - menu.PointToScreen(new())) / dpi;
        var bounds = new Rect(menu.RenderSize);
        bounds.Union(new Rect((Point)offset, child.RenderSize));
        var canvas = new Canvas { Background = Appearance.Resource("Base") };
        void Add(FrameworkElement view, Vector position)
        {
            var brush = new VisualBrush(view) { ViewboxUnits = BrushMappingMode.Absolute, Viewbox = new Rect(view.RenderSize) };
            var image = new Border { Width = view.ActualWidth, Height = view.ActualHeight, Background = brush };
            Canvas.SetLeft(image, position.X - bounds.X + 12);
            Canvas.SetTop(image, position.Y - bounds.Y + 12);
            canvas.Children.Add(image);
        }
        Add(menu, new());
        Add(child, offset);
        var size = new Size(bounds.Width + 24, bounds.Height + 24);
        canvas.Measure(size);
        canvas.Arrange(new Rect(size));
        Picture(canvas, name);
    }

    private static void CheckSpacing(ItemsControl menu, FrameworkElement surface, bool icons = false)
    {
        var rows = menu.Items.OfType<MenuItem>().ToArray();
        var left = rows.Select(i => Part<ContentPresenter>(i, "Title").TranslatePoint(new(), surface).X).ToArray();
        var inset = left[0] - FindVisual<Border>(surface, "Surface")!.TranslatePoint(new(), surface).X;
        Check(left.Max() - left.Min() < 1, "all command labels line up within one popup");
        var marked = rows.Where(i => i.IsChecked || i.Tag is "Partial").ToArray();
        if (marked.Length > 0) inset -= 18;
        Check(icons ? inset is >= 35 and <= 41 : inset is >= 11 and <= 16, $"compact left inset on {rows[0].Header} ({inset})");
        foreach (var item in marked)
        {
            var mark = Part<FrameworkElement>(item, "Check");
            var next = Part<ContentPresenter>(item, item.Icon == null ? "Title" : "Symbol");
            var gap = next.TranslatePoint(new(), item).X - mark.TranslatePoint(new(mark.ActualWidth, 0), item).X;
            Check(mark.IsVisible && mark.ActualWidth == 12 && mark.TranslatePoint(new(), item).X is >= 8 and <= 10 &&
                  gap is >= 5 and <= 7, "check or dash precedes the icon or label");
        }
        Check(rows.All(i => i.ActualHeight >= 28 && (i.Header is not string || i.ActualHeight <= 31)), "compact row heights");
        var right = rows.Where(i => i.InputGestureText.Length > 0).Select(i => Part<TextBlock>(i, "Keys"))
            .Select(k => k.TranslatePoint(new(k.ActualWidth, 0), surface).X).ToArray();
        if (right.Length > 1) Check(right.Max() - right.Min() < 1, "right-aligned shortcuts");
        Check(rows.All(i => i.FontFamily.Equals(Application.Current.FindResource("UI"))), "Chinese labels use UI font");
        Check(rows.All(i => Part<ContentPresenter>(i, "Title").DesiredSize.Width <=
              Part<ContentPresenter>(i, "Title").ActualWidth + 1), "title not clipped");
    }

    private static void TrayMenuChecks(DesktopHost host)
    {
        var tray = host.StatusIcon!;
        var area = SystemParameters.WorkArea;
        var scale = Native.Scale(new(0, 0));
        var bottomRight = new DrawingPoint((int)(area.Right * scale) - 2, (int)(area.Bottom * scale) - 1);
        var topLeft = new DrawingPoint((int)(area.Left * scale) + 1, (int)(area.Top * scale) + 1);
        ContextMenu Show(DrawingPoint point)
        {
            var menu = tray.OpenMenu(point);
            Pump(180);
            Check(menu.IsOpen && menu.IsVisible, "tray opens without history");
            var start = menu.PointToScreen(new());
            var end = menu.PointToScreen(new(menu.ActualWidth, menu.ActualHeight));
            Check(start.X >= area.Left * scale - 1 && start.Y >= area.Top * scale - 1 &&
                  end.X <= area.Right * scale + 1 && end.Y <= area.Bottom * scale + 1, "tray stays on screen");
            return menu;
        }
        var prefs = host.Windows;
        var change = host.SaveWindowsAsync(prefs with { Theme = "light" });
        Until(() => change.IsCompletedSuccessfully && !Appearance.Dark, "light menu theme");
        var menu = Show(bottomRight);
        Picture(menu, "tray");
        CheckSpacing(menu, menu, icons: true);
        Check(menu.Items.OfType<MenuItem>().All(i => i.Icon is Viewbox { Width: 16 }), "each tray action has its own vector icon");
        Check(Command(menu, "打开剪贴板历史").InputGestureText == host.HistoryKeys &&
              Command(menu, "启动 Plio Stack").InputGestureText == host.StackKeys, "tray displays active shortcuts");
        var pause = Command(menu, "暂停记录");
        var child = OpenChild(pause);
        PictureMenu(menu, child, "tray-expanded");
        CheckSpacing(pause, child);
        Check(child.PointToScreen(new()).X < pause.PointToScreen(new()).X, "submenu flips at right edge");
        Check(pause.Items.Count == 3, "three pause durations");
        MenuKey(Command(pause, "15 分钟"), Key.Escape);
        Check(!pause.IsSubmenuOpen && menu.IsOpen, "Escape dismisses nested popup first");
        menu.IsOpen = false;
        Until(() => !menu.IsOpen && !((Window)menu.PlacementTarget).IsVisible, "dismissing tray releases temporary owner");

        var first = Show(topLeft);
        menu = Show(bottomRight);
        Until(() => !first.IsOpen && !((Window)first.PlacementTarget).IsVisible, "only one tray popup can stay open");
        var other = new Window { Width = 160, Height = 80 };
        other.Show();
        other.Activate();
        Until(() => !menu.IsOpen && !((Window)menu.PlacementTarget).IsVisible, "tray closes when another window activates");
        other.Close();

        change = host.SaveWindowsAsync(prefs with { Theme = "dark", Animations = false });
        Until(() => change.IsCompletedSuccessfully && Appearance.Dark, "apply dark theme to tray menu");
        menu = Show(topLeft);
        Picture(menu, "tray-dark");
        pause = Command(menu, "暂停记录");
        child = OpenChild(pause);
        PictureMenu(menu, child, "tray-expanded-dark");
        Check(child.PointToScreen(new()).X > pause.PointToScreen(new()).X, "submenu opens inward at left edge");
        var manual = Command(pause, "直到手动恢复");
        MenuKey(manual, Key.Enter);
        Until(() => host.State.Paused && !menu.IsOpen, "tray pause via keyboard");
        menu = Show(bottomRight);
        var resume = Command(menu, "恢复记录");
        Check(!resume.HasItems, "resume replaces submenu while paused");
        MenuKey(resume, Key.Enter);
        Until(() => !host.State.Paused && !menu.IsOpen, "tray resume");
        change = host.SaveWindowsAsync(prefs);
        Until(() => change.IsCompletedSuccessfully, "restore preferences after tray theme test");
        menu = Show(bottomRight);
        var history = Command(menu, "打开剪贴板历史");
        MenuKey(history, Key.Enter);
        Until(() => host.Panel?.IsPresented == true && !menu.IsOpen, "open history from tray");
        Console.WriteLine("PASS  tray shortcuts, pause and resume, Enter, Escape, themes and screen edges");
    }

    private static void BoardMenuChecks(HistoryWindow panel, Card text, Card color)
    {
        ContextMenu More()
        {
            Click(panel.More);
            Until(() => panel.ActiveMenu?.IsOpen == true, "open panel controls");
            Pump(140);
            return panel.ActiveMenu!;
        }
        ContextMenu RightClick(Card card)
        {
            var view = panel.VisibleCards.Single(v => v.Card.Id == card.Id);
            view.RaiseEvent(new MouseButtonEventArgs(Mouse.PrimaryDevice, Environment.TickCount, MouseButton.Right)
                { RoutedEvent = Mouse.PreviewMouseDownEvent });
            Until(() => panel.ActiveMenu?.IsOpen == true, "open card actions");
            Pump(140);
            return panel.ActiveMenu!;
        }
        static string[] Titles(ContextMenu menu) =>
            menu.Items.Cast<object>().Select(i => i is MenuItem option ? (string)option.Header : "|").ToArray();
        var controls = new[] { "暂停记录", "设置…", "|", "清空历史记录", "|", "退出 Plio" };
        var menu = More();
        Check(Titles(menu).SequenceEqual(controls) && !Command(menu, "暂停记录").HasItems,
            "single-selection More contains only panel commands, including one-click pause and quit");
        Picture(menu, "panel-more");
        CheckSpacing(menu, menu);
        var initialGeneration = panel.Host.State.ClearGeneration;
        MenuKey(Command(menu, "清空历史记录"), Key.Enter);
        Until(() => panel.BatchOverlay.IsVisible, "panel clear asks for confirmation in place");
        KeyPress(panel, Key.Enter);
        Check(panel.BatchOverlay.IsVisible && initialGeneration == panel.Host.State.ClearGeneration,
            "Enter cannot accidentally confirm a destructive sheet");
        KeyPress(panel, Key.Escape);
        Check(panel.IsPresented && !panel.BatchOverlay.IsVisible && initialGeneration == panel.Host.State.ClearGeneration,
            "cancelling panel clear preserves the deck");
        menu = More();
        MenuKey(Command(menu, "暂停记录"), Key.Enter);
        Until(() => panel.Host.State.Paused && !menu.IsOpen, "pause from panel");
        menu = More();
        MenuKey(Command(menu, "恢复记录"), Key.Enter);
        Until(() => !panel.Host.State.Paused && !menu.IsOpen, "resume from panel");

        var unpinned = RightClick(panel.Deck.Items.OfType<Card>().First(c => c.Kind == "image"));
        Check(Titles(unpinned).SequenceEqual(["粘贴", "加入 Plio Stack", "预览", "|", "编辑", "固定到", "重命名…", "删除"]),
            "image menu has edit, no plain paste and no permanent delete in history");
        var stackKeys = panel.Host.Registered(Gesture.Stack) ? panel.Host.StackKeys : "";
        Check(Command(unpinned, "加入 Plio Stack").InputGestureText == stackKeys, "single Stack shortcut");
        Check(Command(unpinned, "预览").InputGestureText == "Space", "preview shortcut while browsing");
        var groups = Command(unpinned, "固定到");
        var popup = OpenChild(groups);
        Picture(popup, "pins-unchecked");
        CheckSpacing(groups, popup, icons: true);
        Check(groups.Items.OfType<MenuItem>().All(item => !Part<FrameworkElement>(item, "Check").IsVisible),
              "unpinned card has no check or dash");
        unpinned.IsOpen = false;
        Pump(120);
        menu = RightClick(text);
        Check(Titles(menu).SequenceEqual(["粘贴", "粘贴为纯文本", "加入 Plio Stack", "预览", "|", "编辑", "固定到", "重命名…", "删除"]) &&
              Command(menu, "编辑").InputGestureText == "Ctrl+E", "single card actions stay on the context menu");
        CheckSpacing(menu, menu);
        var pins = Command(menu, "固定到");
        var parentWidth = menu.ActualWidth;
        var parentLabel = Part<ContentPresenter>(pins, "Title");
        var parentX = parentLabel.TranslatePoint(new(), menu).X;
        var child = OpenChild(pins);
        Picture(child, "pins");
        PictureMenu(menu, child, "boards");
        Check(menu.ActualWidth == parentWidth && parentLabel.TranslatePoint(new(), menu).X == parentX,
              "opening a checkable submenu does not shift or widen the parent");
        CheckSpacing(pins, child, icons: true);
        var included = Command(pins, "常用");
        var absent = Command(pins, "实用链接");
        Check(included.IsChecked && !absent.IsChecked && Part<FrameworkElement>(included, "Check").IsVisible &&
              !Part<FrameworkElement>(absent, "Check").IsVisible, "selection indicators");
        foreach (var item in pins.Items.OfType<MenuItem>())
        {
            var icon = Part<ContentPresenter>(item, "Symbol");
            var title = Part<ContentPresenter>(item, "Title");
            var gap = title.TranslatePoint(new(), item).X - icon.TranslatePoint(new(icon.ActualWidth, 0), item).X;
            Check(icon.IsVisible && gap is > 6 and < 11, "board menu has one compact leading icon column");
            if (!item.IsCheckable) continue;
            var dot = FindVisual<System.Windows.Shapes.Ellipse>(icon);
            var group = panel.Boards.Single(b => b.Name == (string)item.Header);
            Check(dot is { IsVisible: true, Width: 10, Fill: SolidColorBrush ink } &&
                  ink.Color == Appearance.Brush(Appearance.BoardColors[group.Color]).Color &&
                  dot.TranslatePoint(new(), item).X is >= 27 and <= 31,
                  "group color is between the membership mark and the title");
        }
        menu.IsOpen = false;
        Pump(120);
        panel.Selection.Toggle(color.Id);
        var batch = new[] { "合并粘贴", "复制", "加入 Plio Stack", "合并预览…", "|", "批量分组…", "新建分组并固定…", "|",
            "删除", "|", "全选", "取消多选" };
        menu = More();
        Check(Titles(menu).SequenceEqual(batch.Append("|").Concat(controls)), "multi-selection More prepends batch actions");
        Check(Command(menu, "加入 Plio Stack").InputGestureText == stackKeys, "batch Stack shortcut");
        Picture(menu, "more-batch");
        panel.Refresh();
        Until(() => panel.PageLoad.IsCompletedSuccessfully, "metadata refresh with menu open");
        MenuKey(Command(menu, "批量分组…"), Key.Enter);
        Until(() => panel.BatchOverlay.IsVisible, "batch membership sheet");
        Pump(170);
        Picture(panel, "boards-batch");
        var buttons = FindVisual<UniformGrid>(panel.BatchDialog)!.Children.OfType<Button>().ToArray();
        var work = buttons.Single(b => (string)b.ToolTip == "工作");
        string State() => System.Windows.Automation.AutomationProperties.GetHelpText(work);
        Check(State() == "部分加入", "partial membership displayed");
        Click(work);
        Check(State() == "全部加入", "partial membership to all");
        Click(work);
        Check(State() == "未加入", "all to none");
        Click(work);
        Check(State() == "部分加入", "third click restores partial membership");
        KeyPress(panel, Key.Escape);
        menu = RightClick(text);
        Check(Titles(menu).SequenceEqual(batch), "right-clicking a selected card keeps just the batch groups");
        MenuKey(Command(menu, "合并预览…"), Key.Enter);
        Until(() => FindVisual<TextBox>(panel.BatchDialog)?.Text == text.PreviewText + "\r\n" + color.PreviewText,
            "combined preview follows selection order");
        KeyPress(panel, Key.Escape);
        panel.Selection.Toggle(panel.Deck.Items.OfType<Card>().First(c => c.Kind == "image").Id);
        menu = More();
        Check(Titles(menu)[0] == "批量粘贴" && !Titles(menu).Contains("合并预览…"), "binary batches cannot preview as text");
        MenuKey(Command(menu, "取消多选"), Key.Enter);
        Check(!panel.Selection.Multiple, "collapse selection from panel controls");
        // Restore the selection even if the test desktop never activated the submenu.
        RaiseKey(panel, Key.Home);
        Check(panel.Selection.Focus == text.Id && !panel.Selection.Multiple, "leave batch selection after menu");
        var tab = panel.Tabs.Children.OfType<BoardTab>().First(i => i.BoardId != null);
        tab.RaiseEvent(new MouseButtonEventArgs(Mouse.PrimaryDevice, Environment.TickCount, MouseButton.Right)
            { RoutedEvent = UIElement.PreviewMouseRightButtonUpEvent });
        Pump(180);
        var board = panel.ActiveMenu!;
        CheckSpacing(board, board);
        var chooser = (StackPanel)board.Items.OfType<MenuItem>().Single(i => i.Header is StackPanel).Header;
        Check(chooser.Children.Count == Appearance.BoardColors.Count && chooser.IsHitTestVisible, "board color palette remains interactive");
        Picture(board, "board");
        board.IsOpen = false;
        Pump();
        LongMenuChecks(panel.More);
        Console.WriteLine("PASS  compact left-aligned board names, mixed selection, colors and scrolling");
    }

    private static void LongMenuChecks(FrameworkElement anchor)
    {
        var menu = new ContextMenu { Placement = PlacementMode.Top, PlacementTarget = anchor };
        var group = new MenuItem { Header = "固定到" };
        var count = (int)Math.Ceiling(SystemParameters.WorkArea.Height / 28) + 8;
        for (int i = 0; i < count; i++)
            group.Items.Add(new MenuItem
            {
                Header = $"测试_分组 {i}", IsCheckable = true,
                Icon = new Grid { Width = 14, Children = { Appearance.Dot("blue", 10) } }
            });
        var last = new MenuItem { Header = "新建分组并固定…", Icon = Appearance.Glyph("plus", 14, null) };
        group.Items.Add(last);
        menu.Items.Add(group);
        Menus.Open(menu, false);
        Pump(170);
        var child = OpenChild(group);
        var scroll = FindVisual<ScrollViewer>(child)!;
        Check(scroll.ScrollableHeight > 0 && child.ActualHeight <= SystemParameters.WorkArea.Height + 1,
            "long submenu fits the work area and can scroll");
        var first = (MenuItem)group.Items[0];
        Check(FindVisual<TextBlock>(Part<ContentPresenter>(first, "Title"))?.Text == "测试_分组 0",
            "underscores in user-defined group names are literal");
        last.BringIntoView();
        Pump(100);
        Check(scroll.VerticalOffset > 0 && last.TranslatePoint(new(0, last.ActualHeight), scroll).Y <= scroll.ActualHeight + 1,
            "last action stays accessible in long menus");
        menu.IsOpen = false;
        Pump(130);
    }

    private static void StackMenuChecks(DesktopHost host, StackWindow window)
    {
        var initial = host.Stack.Plain;
        for (int i = 0; i < 2; i++)
        {
            Click(window.Options);
            Pump(180);
            var menu = PresentationSource.CurrentSources.OfType<HwndSource>()
                .Select(s => FindVisual<ContextMenu>(s.RootVisual))
                .Single(m => m?.PlacementTarget == window.Options && m.IsOpen)!;
            var plain = Command(menu, "以纯文本粘贴");
            Check(plain.IsCheckable && Part<FrameworkElement>(plain, "Check").IsVisible == host.Stack.Plain, "plain text checkmark");
            Picture(menu, host.Stack.Plain ? "stack-menu" : "stack-menu-unchecked");
            CheckSpacing(menu, menu);
            MenuKey(plain, Key.Enter);
            Until(() => !menu.IsOpen && host.Stack.Plain == (i == 0 ? !initial : initial), "switch Stack plain text");
        }
        Console.WriteLine("PASS  Stack menu, shortcuts and plain text toggle");
    }
}
