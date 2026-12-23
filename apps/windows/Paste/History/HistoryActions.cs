using System.Diagnostics;
using System.Windows.Controls.Primitives;

namespace Paste;

internal partial class HistoryWindow
{
    private bool modal;
    private sealed record NameEdit(TextBox Field, Func<string, Task> Save, CardView? View);
    private NameEdit? nameEdit;

    private void OpenMenu(FrameworkElement anchor, ContextMenu popup, PlacementMode placement = PlacementMode.MousePoint)
    {
        if (menu != null) menu.IsOpen = false;
        HideSearchOverlays();
        menu = popup;
        popup.PlacementTarget = anchor;
        popup.Placement = placement;
        popup.Closed += (_, _) =>
        {
            if (popup != menu) return;
            menu = null;
            if (nameEdit != null) nameEdit.Field.Focus();
            else RestorePanelFocus();
        };
        Menus.Open(popup, Host.Settings.ShowDuringScreenSharing);
    }

    private void OpenMore()
    {
        if (FocusDraft() || modal) return;
        var popup = new ContextMenu();
        if (Selected is { Length: > 1 } selection)
        {
            AddCardActions(popup, selection);
            popup.Items.Add(new Separator());
        }
        popup.Items.Add(Host.State.Paused
            ? Appearance.ActionItem("恢复记录", () => Host.Pause(null))
            : Appearance.ActionItem("暂停记录", () => Host.Pause(0)));
        popup.Items.Add(Appearance.ActionItem("设置…", Host.ShowSettings));
        popup.Items.Add(new Separator());
        var clear = Appearance.ActionItem("清空历史记录", ConfirmPanelClear);
        clear.Foreground = Appearance.Resource("Danger");
        popup.Items.Add(clear);
        popup.Items.Add(new Separator());
        popup.Items.Add(Appearance.ActionItem("退出 Plio", () => Application.Current.Shutdown()));
        OpenMenu(More, popup, PlacementMode.Top);
    }

    private void CardMenu(FrameworkElement anchor, Card card)
    {
        if (!Selection.Contains(card.Id)) { Selection.Single(card.Id); UpdateSelection(); }
        var popup = new ContextMenu();
        AddCardActions(popup, Selected);
        OpenMenu(anchor, popup);
    }

    private void AddCardActions(ContextMenu popup, Card[] selected)
    {
        if (selected.Length == 0) return;
        var context = (session, ScopeBoard, searching);
        var ids = selected.Select(c => c.Id).ToArray();
        // OCR and link metadata refresh the page even while a menu is open.
        // Only the session, action scope and ordered targets must stay put.
        bool Current() => IsPresented && ready && Draft == null && !modal &&
            context == (session, ScopeBoard, searching) && Selection.Ids.SequenceEqual(ids);
        void Add(string name, Action run, string? shortcut = null, bool destructive = false)
        {
            var item = Appearance.ActionItem(name, () => { if (Current()) run(); }, shortcut);
            if (destructive) item.Foreground = Appearance.Resource("Danger");
            popup.Items.Add(item);
        }

        var stackKeys = Host.Registered(Gesture.Stack) ? Host.StackKeys : null;
        var batch = selected.Length > 1;
        if (batch)
        {
            var textual = selected.All(c => c.IsText);
            Add(textual ? "合并粘贴" : "批量粘贴", () => Deliver());
            Add("复制", () => Deliver(copy: true));
            Add("加入 Plio Stack", AddToStack, stackKeys);
            if (textual) Add("合并预览…", () => ShowMergedPreview(ids));
            popup.Items.Add(new Separator());
            if (Boards.Length > 0) Add("批量分组…", () => ShowBatchBoards(selected));
            Add("新建分组并固定…", () => EditGroup(null, ids));
            popup.Items.Add(new Separator());
        }
        else
        {
            var card = selected[0];
            Add("粘贴", () => Deliver());
            if (card.Kind != "image") Add("粘贴为纯文本", () => Deliver(plain: true));
            Add("加入 Plio Stack", AddToStack, stackKeys);
            Add("预览", TogglePreview, searching && !browsingResults ? "Ctrl+Space" : "Space");
            if (card.Kind is "files" or "link")
                Add(card.Kind == "link" ? "在浏览器中打开" : "在资源管理器中显示", () => OpenExternal(card));
            popup.Items.Add(new Separator());
            if (card.CanEdit) Add("编辑", BeginContentEdit, "Ctrl+E");
            var pins = new MenuItem { Header = "固定到" };
            foreach (var group in Boards)
            {
                var included = card.PinboardIds.Contains(group.Id);
                var item = new MenuItem
                {
                    Header = group.Name, IsCheckable = true, IsChecked = included,
                    Icon = new Grid { Width = 14, Children = { Appearance.Dot(group.Color, 10) } }
                };
                item.Click += (_, _) =>
                {
                    if (Current()) ChangePins(selected, included ? [] : [group.Id], included ? [group.Id] : []);
                };
                pins.Items.Add(item);
            }
            if (Boards.Length > 0) pins.Items.Add(new Separator());
            var create = Appearance.ActionItem("新建分组并固定…", () => { if (Current()) EditGroup(null, ids); });
            create.Icon = Appearance.Glyph("plus", 14, null);
            pins.Items.Add(create);
            popup.Items.Add(pins);
            Add("重命名…", () => RenameCard(card), "F2");
        }
        if (!searching || ScopeBoard != null)
            Add(ScopeBoard == null ? "删除" : "从分组移出", () => RemoveSelected(false), destructive: batch);
        if (searching || ScopeBoard != null)
            Add("彻底删除…", () => RemoveSelected(true), destructive: batch);
        if (batch)
        {
            popup.Items.Add(new Separator());
            Add("全选", () => { Selection.All(cards); UpdateSelection(); });
            Add("取消多选", () => { Selection.Single(Selection.Focus); UpdateSelection(true); });
        }
    }

    private async void OpenExternal(Card card)
    {
        try
        {
            var detail = await Task.Run(() => Host.Engine.Detail(card.Id));
            ProcessStartInfo launch;
            if (detail.Kind == "link" && WebPreview.HttpUrl(detail.Text) is { } uri)
                launch = new(uri.AbsoluteUri) { UseShellExecute = true };
            else if (detail.Files?.FirstOrDefault(f => f.Exists) is { } file && Path.IsPathFullyQualified(file.Path))
            {
                launch = new(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe"));
                launch.ArgumentList.Add("/select,");
                launch.ArgumentList.Add(file.Path);
            }
            else throw new InvalidOperationException("无法打开此项目。");
            Dismiss();
            Process.Start(launch)?.Dispose();
        }
        catch (Exception error) { Host.Notice(DesktopHost.Describe(error)); }
    }

    private void BoardMenu(Button tab, Pinboard group)
    {
        var popup = new ContextMenu();
        popup.Items.Add(Appearance.ActionItem("重命名…", () => EditGroup(group, [])));
        popup.Items.Add(Appearance.ActionItem("删除分组…", () => DeleteBoard(group)));
        popup.Items.Add(new Separator());
        popup.Items.Add(ColorChoices(popup, group.Color, color => Change(() => Host.Engine.UpdateBoard(group.Id, color: color))));
        OpenMenu(tab, popup);
    }

    private static MenuItem ColorChoices(ContextMenu popup, string selected, Action<string> choose)
    {
        var choices = new StackPanel { Orientation = Orientation.Horizontal };
        foreach (var color in Appearance.BoardColors.Keys)
        {
            var button = Appearance.Tool("", color, () =>
            {
                popup.IsOpen = false;
                choose(color);
            });
            button.Width = button.Height = button.MinWidth = 25;
            button.Padding = new(0);
            button.Content = Appearance.Dot(color, 15);
            if (selected == color) button.BorderBrush = Appearance.Resource("Primary");
            choices.Children.Add(button);
        }
        return new MenuItem { Header = choices, StaysOpenOnClick = true };
    }

    private void EditGroup(Pinboard? group, string[] ids)
    {
        var color = group?.Color ?? Appearance.BoardColors.Keys.ElementAt(Random.Shared.Next(Appearance.BoardColors.Count));
        var pick = Appearance.Tool("", "选择分组颜色");
        pick.Width = pick.MinWidth = pick.Height = 26;
        pick.Padding = new(0);
        pick.Content = Appearance.Dot(color, 15);
        pick.Click += (_, _) =>
        {
            var popup = new ContextMenu();
            popup.Items.Add(ColorChoices(popup, color, next =>
            {
                color = next;
                pick.Content = Appearance.Dot(next, 15);
                EnterControl(pick, .8, 160);
            }));
            OpenMenu(pick, popup, PlacementMode.Top);
        };
        TabScroll.Visibility = Visibility.Hidden;
        Motion.To(SearchRow, OpacityProperty, 0, 0);
        EditIcon.Content = pick;
        Editor.Visibility = Visibility.Visible;
        EnterControl(Editor, .9, 180);
        StartNameEdit(EditBox, group?.Name ?? "未命名", async value =>
        {
            var name = string.IsNullOrWhiteSpace(value) ? "未命名" : value.Trim();
            if (group != null) await Task.Run(() => Host.Engine.UpdateBoard(group.Id, name, color));
            else
            {
                var created = await Task.Run(() => Host.Engine.CreateBoard(name, color, ids));
                if (ids.Length == 0) { board = created.Id; SetSearch(false); }
            }
        });
    }

    private void RenameCard(Card selected)
    {
        var opened = session;
        bool Current() => session == opened && IsPresented && ready && !Editing && !modal && !dragging &&
            resize == null && Draft == null && ActivePreview == null && !Host.Clearing && !Host.Delivery.Busy &&
            !Selection.Multiple && FocusedCard?.Id == selected.Id;
        if (!Current()) return;

        CardView? FindView() => VisibleCards.FirstOrDefault(v => v.DataContext is Card item && item.Id == selected.Id);
        scrollMotion.Stop();
        wheelTarget = null;
        Deck.ScrollIntoView(FocusedCard);
        if (FindView() is { } visible) BeginRename(visible);
        else
        {
            // F2 also works after scrolling the selection out of the virtualized strip.
            Deck.UpdateLayout();
            Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () =>
            {
                if (Current() && FindView() is { } view) BeginRename(view);
            });
        }
    }

    private void BeginRename(CardView view)
    {
        var card = view.Card;
        var field = view.BeginRename();
        if (searching) SetBrowsingResults(true);
        StartNameEdit(field, card.Title, async value =>
        {
            var renamed = await Task.Run(() => Host.Engine.Rename(card.Id, value.Trim()));
            if (nameEdit?.Field == field && view.DataContext is Card current && current.Id == card.Id)
                view.CardTitle.Text = renamed.Title;
        }, view);

        // WPF updates the logical tree while recycling a card. Remove the field
        // after that traversal, before the next input can reach a different card.
        field.DataContextChanged += (_, e) =>
        {
            if (nameEdit?.Field != field || e.NewValue is Card next && next.Id == card.Id) return;
            Dispatcher.BeginInvoke(DispatcherPriority.DataBind, () =>
            {
                if (nameEdit?.Field != field || view.DataContext is Card current && current.Id == card.Id) return;
                EndNameEdit();
                RestorePanelFocus();
                ResumeRefresh();
            });
        };
    }

    private void StartNameEdit(TextBox field, string value, Func<string, Task> save, CardView? view = null)
    {
        HideSearchOverlays();
        var edit = nameEdit = new(field, save, view);
        field.Text = value;
        if (view != null && Keyboard.Focus(field) == field)
        {
            field.SelectAll();
            return;
        }
        Dispatcher.BeginInvoke(DispatcherPriority.Input, () =>
        {
            if (nameEdit != edit || !IsPresented) return;
            Keyboard.Focus(field);
            field.SelectAll();
        });
    }

    private void EndNameEdit()
    {
        if (nameEdit is not { } edit) return;
        nameEdit = null;
        if (edit.View is { } view) view.EndRename(edit.Field);
        else
        {
            Editor.Visibility = Visibility.Collapsed;
            if (!IsPresented) return;
            SetSearch(searching);
            BuildTabs();
        }
    }

    private async void FinishEdit(bool commit)
    {
        if (composing || modal || nameEdit is not { } edit) return;
        if (edit.View?.DataContext is Card card && edit.Field.Text.Trim() == card.Title) commit = false;
        if (commit)
        {
            modal = true;
            edit.Field.IsReadOnly = true;
            try { await edit.Save(edit.Field.Text); }
            catch (Exception error) { Host.Notice(DesktopHost.Describe(error)); return; }
            finally { modal = false; edit.Field.IsReadOnly = false; }
            if (nameEdit != edit) { Host.HistoryEdited(); return; }
        }
        EndNameEdit();
        RestorePanelFocus();
        if (commit) Host.HistoryEdited();
        ResumeRefresh();
    }

    private bool Confirm(string title, string message)
    {
        modal = true;
        try
        {
            return MessageBox.Show(this, message, title, MessageBoxButton.YesNo, MessageBoxImage.Warning,
                MessageBoxResult.No) == MessageBoxResult.Yes;
        }
        finally { modal = false; RestorePanelFocus(); }
    }

    private async void DeleteBoard(Pinboard group)
    {
        try
        {
            if (!await Task.Run(() => Host.Engine.DeleteBoard(group.Id, false)))
            {
                if (!Confirm("删除分组", $"删除「{group.Name}」？历史和其他分组中的卡片会保留。只存在于此分组的内容将被删除。")) return;
                await Task.Run(() => Host.Engine.DeleteBoard(group.Id, true));
            }
            if (ScopeBoard == group.Id) SwitchBoard(null);
            Host.HistoryEdited();
        }
        catch (Exception error) { Host.Notice(DesktopHost.Describe(error)); }
    }

    private void RemoveSelected(bool permanent)
    {
        var selected = Selected;
        if (selected.Length == 0) return;
        var ids = selected.Select(c => c.Id).ToArray();
        if (permanent)
        {
            ShowConfirmation(ids.Length > 1 ? "彻底删除所选卡片？" : "彻底删除卡片？",
                "所选卡片将从历史和所有分组中删除，此操作无法撤销。", "彻底删除", () =>
                {
                    if (Selection.Ids.SequenceEqual(ids))
                        Change(() => Host.Engine.Batch(ids, new { action = "delete_permanently" }));
                });
        }
        else if (ScopeBoard is { } group) ChangePins(selected, [], [group]);
        else if (!searching)
        {
            var keep = selected.Where(c => c.PinboardIds.Length > 0).Select(c => c.Id).ToArray();
            Change(() => Host.Engine.Batch(ids, new { action = "remove_from_history", require_retained = keep }));
        }
    }

    private void ChangePins(Card[] selected, string[] add, string[] remove)
    {
        if (add.Length + remove.Length == 0 || selected.Length == 0) return;
        var keep = selected.Where(c => c.InHistory || add.Length != 0 || c.PinboardIds.Except(remove).Any())
            .Select(c => c.Id).ToArray();
        var ids = selected.Select(c => c.Id).ToArray();
        void Apply() => Change(() =>
        {
            var changed = Host.Engine.Batch(ids, new
            {
                action = "set_pinboards",
                add_to = add,
                remove_from = remove,
                require_retained = keep
            });
            if (!changed && add.Length != 0) Dispatcher.BeginInvoke(() => Host.Notice("卡片已在分组中"));
        });
        if (keep.Length != selected.Length)
            ShowConfirmation("移出分组？", "移出后不再保存在历史或其他分组的卡片会被彻底删除，此操作无法撤销。",
                "移出", () => { if (Selection.Ids.SequenceEqual(ids)) Apply(); });
        else Apply();
    }

    private async void Change(Action update)
    {
        if (modal) return;
        modal = true;
        try { await Task.Run(update); }
        catch (Exception ex) { Host.Notice(DesktopHost.Describe(ex)); }
        finally
        {
            modal = false;
            Host.HistoryEdited();
            ResumeRefresh();
        }
    }
}
