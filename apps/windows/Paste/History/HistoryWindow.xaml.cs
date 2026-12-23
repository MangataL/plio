using System.Collections.ObjectModel;
using System.Text.Json;
using System.Windows.Interop;
using System.Windows.Media.Media3D;

namespace Paste;

internal partial class HistoryWindow : Window
{
    private const int PageSize = 40;
    private readonly ObservableCollection<Card> cards = [];
    private readonly Filters filters = new();
    private readonly DispatcherTimer revisions = new() { Interval = TimeSpan.FromMilliseconds(500) };
    private readonly DispatcherTimer times = new() { Interval = TimeSpan.FromMinutes(1) };
    private string? board, deferredArrival;
    private JsonElement? cursor;
    private long ticket, session, metadata;
    private bool searching, ready, loadingMore, composing, suppressQuery, dragging, deferredReload;
    internal Task PageLoad { get; private set; } = Task.CompletedTask;
    private PasteTarget target;
    private ModifierKeys heldOnOpen;
    private PreviewWindow? previewWindow;
    private PreviewPane? ActivePreview => previewWindow?.Pane is { Active: true } pane ? pane : null;
    private SourceApp[] sources = [];
    private Card? hover;
    private ContextMenu? menu;
    internal ContextMenu? ActiveMenu => menu;
    private ScrollViewer? Scroll => Deck.Template.FindName("CardScroll", Deck) as ScrollViewer;

    internal bool IsPresented => IsVisible && !leaving;
    internal DesktopHost Host { get; }
    internal Pinboard[] Boards { get; private set; } = [];
    internal Selection Selection { get; } = new();
    internal HashSet<CardView> VisibleCards { get; } = [];
    internal Card? FocusedCard => cards.FirstOrDefault(c => c.Id == Selection.Focus);
    internal string? MembershipCard => HoverBoard != null || dragging || Editing ? null : hover?.Id ?? Selection.Focus;
    internal string? ScopeBoard => searching ? filters.Board : board;
    internal string? HoverBoard { get; private set; }
    internal bool Editing => nameEdit != null;
    private Card[] Selected
    {
        get
        {
            if (!ready || cards.Count == 0) return [];
            if (!Selection.Multiple) return FocusedCard is { } card ? [card] : [];
            var byId = cards.ToDictionary(c => c.Id);
            return Selection.Ids.Where(byId.ContainsKey).Select(id => byId[id]).ToArray();
        }
    }

    public HistoryWindow(DesktopHost host)
    {
        Host = host;
        savedHeight = host.Windows.PanelHeight;
        InitializeComponent();
        More.Content = Appearance.Glyph("more", 16);
        SourceInitialized += (_, _) =>
        {
            Native.ConfigureOverlay(this, false);
            HwndSource.FromHwnd(Native.Handle(this))?.AddHook(ObserveComposition);
        };
        ConfigureSearch();
        Deck.ItemsSource = cards;
        revisions.Tick += (_, _) =>
        {
            var value = Host.Engine.MetadataRevision();
            if (metadata != value) { metadata = value; Refresh(); }
        };
        times.Tick += (_, _) =>
        {
            foreach (var view in VisibleCards) if (view.DataContext is Card card) view.TimeText.Text = card.RelativeTime;
        };
        ConfigureOutsideClick();
        TextCompositionManager.AddPreviewTextInputStartHandler(this, (_, _) =>
        {
            if (!Editing && (!searching || browsingResults)) BeginSearch();
            composing = true;
        });
        TextCompositionManager.AddPreviewTextInputHandler(this, CommitSearchInput);
        LostKeyboardFocus += (_, _) => composing = false;
        Closing += (_, e) => { if (IsVisible) { e.Cancel = true; Dismiss(); } };
    }

    private nint ObserveComposition(nint hwnd, int msg, nint w, nint l, ref bool handled)
    {
        // An outgoing panel has already returned focus to the destination.
        if (leaving && msg == 0x0021) { handled = true; return 4; } // MA_NOACTIVATEANDEAT
        // A cancelled IME candidate can end without a committed TextInput.
        if (msg == 0x010D) composing = true;  // WM_IME_STARTCOMPOSITION
        if (msg == 0x010E) composing = false; // WM_IME_ENDCOMPOSITION
        return 0;
    }

    public void Present(PasteTarget destination)
    {
        target = destination;
        heldOnOpen = Keyboard.Modifiers;
        session++;
        // Start fetching while the HWND is being positioned. A warm query
        // can then join the first layout instead of rendering an empty deck.
        metadata = Host.Engine.MetadataRevision();
        var request = ++ticket;
        ready = loadingMore = false;
        var firstPage = ReadPageAsync(new(), PageSize, false);
        Appearance.Apply();
        var interrupting = PrepareSlide();
        Appearance.Backdrop(this);
        ApplySettings();
        board = null;
        SetSearch(false);
        Selection.Single(null);
        hover = null;
        HoverBoard = null;
        Empty.Visibility = Visibility.Collapsed;
        Show();
        ShowSlide(interrupting);
        Native.SetForegroundWindow(Native.Handle(this));
        Activate();
        FocusSearch();
        revisions.Start();
        times.Start();
        var load = ReloadAsync(request, reset: true, arrival: null, debounce: false, firstPage);
        if (request == ticket) PageLoad = load;
    }

    internal void RefreshAppearance()
    {
        Appearance.Backdrop(this);
        if (!IsPresented) return;
        if (!Appearance.Motion)
        {
            slide.Finish();
            scrollMotion.Finish();
            ResetPageMotion();
        }
        Draft?.RefreshAppearance();
        UpdateSelection();
        SelectTab(false);
    }

    public void ApplySettings()
    {
        Resume.Visibility = Host.State.Paused ? Visibility.Visible : Visibility.Collapsed;
        Appearance.Protect(this, Host.Settings.ShowDuringScreenSharing);
        previewWindow?.Pane?.ApplySettings();
        if (Draft != null) Appearance.Protect(Draft, Host.Settings.ShowDuringScreenSharing);
        if (IsPresented) UpdateSelection();
    }

    public void Dismiss(bool animate = false)
    {
        if (!IsVisible) return;
        if (leaving)
        {
            if (!animate) slide.Finish();
            return;
        }
        leaving = true;
        CancelResize();
        if (Draft is { } editor) { Draft = null; editor.Dismiss(); }
        session++;
        ticket++;
        revisions.Stop();
        times.Stop();
        outsideClicks.Stop();
        HideSearchOverlays();
        if (menu != null) menu.IsOpen = false;
        CloseBatch();
        previewWindow?.Pane?.CloseNow();
        EndNameEdit();
        deferredArrival = null;
        deferredReload = false;
        composing = false;
        ready = false;
        // Only return focus while the panel owns it. The user may have switched
        // applications during a large paste, or while a menu was closing.
        if (target.IsValid && Native.GetForegroundWindow() == Native.Handle(this))
            Native.SetForegroundWindow(target.Window);
        cursor = null;
        scrollMotion.Stop();
        tabScrollMotion.Stop();
        ResetPageMotion();
        wheelTarget = null;
        captures.Clear();
        transitions.Clear();
        HideSlide(animate);
        Host.UpdateStackKeys();
    }

    public void Refresh(bool reset = false, string? arrival = null, bool debounce = false, bool inserted = true)
    {
        if (!IsPresented) return;
        if (reset) { deferredArrival = null; captures.Clear(); }
        if (arrival != null) captures[arrival] = inserted;
        deferredArrival = arrival ?? deferredArrival;
        if (ActivePreview != null || dragging || Editing || modal)
        {
            deferredReload = true;
            return;
        }
        if (reset) ready = false;
        loadingMore = false;
        PageLoad = ReloadAsync(++ticket, reset || !ready, deferredArrival, debounce);
    }

    private void ResumeRefresh()
    {
        if (!deferredReload) return;
        deferredReload = false;
        Refresh();
    }

    private record PageResult(CardPage Page, Pinboard[] Boards, SourceApp[]? Apps);

    private Task<PageResult> ReadPageAsync(SearchFilter filter, int limit, bool loadSources) =>
        Task.Run(() => new PageResult(Host.Engine.Query(filter, limit: limit), Host.Engine.Boards(),
            loadSources ? Host.Engine.Sources() : null));

    private async Task ReloadAsync(long request, bool reset, string? arrival, bool debounce, Task<PageResult>? pending = null)
    {
        try
        {
            if (pending == null)
            {
                if (debounce) await Task.Delay(65);
                // Captures, OCR and metadata changes can share a dispatcher turn.
                // Drain them before querying the entire loaded range. The latest
                // request still owns all pending arrivals and their animations.
                else if (!reset) await Dispatcher.Yield(DispatcherPriority.Normal);
                if (ticket != request) return;
                var filter = searching ? filters.Search(SearchBox.Text) : new SearchFilter(board);
                var limit = reset ? PageSize : Math.Max(PageSize, cards.Count + captures.Count);
                pending = ReadPageAsync(filter, limit, searching && (sources.Length == 0 || arrival != null));
            }
            var (page, boards, apps) = await pending;
            if (request != ticket || !IsPresented) return;
            if (ActivePreview != null || dragging || Editing || modal)
            {
                deferredReload = true;
                return;
            }
            deferredArrival = null;
            var oldFocus = FocusedCard;
            var fallback = oldFocus == null ? 0 : cards.IndexOf(oldFocus);
            var previousOffset = Scroll?.HorizontalOffset ?? 0;
            var follow = !Selection.Multiple && arrival != null && page.Items.FirstOrDefault()?.Id == arrival &&
                         !page.TitleOnlyHitIds.Contains(arrival) && (searching || board == null);
            bool appsChanged = apps != null && !apps.SequenceEqual(sources);
            if (apps != null) sources = apps;
            bool changed = !Boards.SequenceEqual(boards) || Tabs.Children.Count == 0;
            bool countsOnly = changed && Tabs.Children.Count > 0 &&
                Boards.Select(b => (b.Id, b.Name, b.Color)).SequenceEqual(boards.Select(b => (b.Id, b.Name, b.Color)));
            Boards = boards;
            if (countsOnly)
            {
                for (int i = 0; i < boards.Length; i++)
                    boardTabs[i].ToolTip = $"{boards[i].Name} · {boards[i].ItemCount} 项";
            }
            else if (changed) BuildTabs();
            if ((!changed || countsOnly) && reset && switchDirection == 0) SelectTab(false);
            if (ScopeBoard != null && !Boards.Any(b => b.Id == ScopeBoard))
            {
                SwitchBoard(null);
                return;
            }
            cursor = page.NextCursor;
            hover = null;
            if (reset) SwitchPage();
            UpdateCards(page, reset);
            // A result that no longer matches after editing must not turn
            // Enter into a paste of a different card. Keep the search active.
            if (searching && !reset && !follow && !Selection.Multiple &&
                (oldFocus == null || cards.All(c => c.Id != oldFocus.Id)))
            {
                Selection.Single(null);
                if (oldFocus != null) FocusSearch();
            }
            else Selection.Reconcile(cards, fallback, reset, follow ? arrival : null);
            ready = true;
            EmptyState();
            UpdateSelection();
            if (FilterPicker.IsOpen && (appsChanged || changed && !countsOnly)) BuildFilterPicker();
            UpdateSuggestions();
            if (reset) ScrollTo(0, 0);
            else if (follow) ScrollTo(0, 300);
            else if (!scrollMotion.Running) Scroll?.ScrollToHorizontalOffset(previousOffset);
        }
        catch (Exception error)
        {
            if (request != ticket) return;
            ready = false;
            Host.Notice(DesktopHost.Describe(error));
        }
    }

    private void DeckWheel(object sender, MouseWheelEventArgs e)
    {
        if (nameEdit?.View != null) { e.Handled = true; return; }
        if (Scroll is not { } scroll) return;
        // Precision pads already send sub-notch deltas. Avoid smoothing them twice.
        ScrollTo((wheelTarget ?? scroll.HorizontalOffset) - e.Delta * 1.65, Math.Abs(e.Delta) < 120 ? 0 : 155);
        e.Handled = true;
    }

    private void TabsWheel(object sender, MouseWheelEventArgs e)
    {
        tabScrollMotion.Stop();
        var strip = (ScrollViewer)sender;
        strip.ScrollToHorizontalOffset(strip.HorizontalOffset - e.Delta);
        e.Handled = true;
    }

    private void DeckScrolled(object sender, ScrollChangedEventArgs e)
    {
        // The active title has its own horizontal scroll for long names.
        if (Scroll is not { } scroll || e.OriginalSource != scroll) return;
        if (ActivePreview != null && (e.HorizontalChange != 0 || e.ViewportWidthChange != 0)) FollowPreview(scroll);
        if (!IsVisible || !ready || loadingMore ||
            scroll.ViewportWidth < 1 || scroll.HorizontalOffset + scroll.ViewportWidth < scroll.ExtentWidth - 600) return;
        _ = MoreAsync();
    }

    internal async Task MoreAsync()
    {
        if (cursor == null || !ready || loadingMore) return;
        loadingMore = true;
        var request = ticket;
        var filter = searching ? filters.Search(SearchBox.Text) : new SearchFilter(board);
        var from = cursor;
        try
        {
            var page = await Task.Run(() => Host.Engine.Query(filter, from));
            if (ticket != request) return;
            var loaded = cards.Select(c => c.Id).ToHashSet();
            foreach (var item in page.Items) if (loaded.Add(item.Id)) cards.Add(item);
            cursor = page.NextCursor;
            // ScrollChanged can still refer to the old extent until the
            // virtualizing panel measures the appended page.
            await Dispatcher.Yield(DispatcherPriority.Loaded);
        }
        catch (Exception ex) { Host.Notice(DesktopHost.Describe(ex)); }
        finally { if (request == ticket) loadingMore = false; }
    }

    private void EmptyState()
    {
        Empty.Visibility = cards.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        EmptyIcon.Text = searching ? "\uE721" : board == null ? "\uE77F" : "\uE840";
        EmptyIcon.FontSize = searching ? 24 : 36;
        EmptyTitle.FontSize = searching ? 13.5 : 16;
        EmptyDetail.Visibility = searching ? Visibility.Collapsed : Visibility.Visible;
        ClearEmptySearch.Visibility = searching ? Visibility.Visible : Visibility.Collapsed;
        if (searching)
        {
            var group = Boards.FirstOrDefault(g => g.Id == filters.Board);
            EmptyTitle.Text = group == null ? "没有找到匹配记录" : $"在「{group.Name}」中未找到匹配记录";
            return;
        }
        EmptyTitle.Text = board == null ? "复制任何内容，这里就会自动记录" : "这个分组还没有卡片";
        EmptyDetail.Text = board == null ?
            $"按 {Host.HistoryKeys} 打开剪贴板历史" : "将历史卡片拖到上方分组，或右键选择「固定到」";
    }

    private void UpdateSelection(bool scroll = false)
    {
        SelectCount.Text = Selection.Multiple ? $"已选 {Selection.Count} 项" : "";
        foreach (var card in VisibleCards) card.UpdateState();
        EmphasizeBoards();
        if (scroll && FocusedCard is { } focus)
        {
            RevealFocus(focus);
            if (cards.IndexOf(focus) >= cards.Count - 4) _ = MoreAsync();
        }
    }

    internal void Hover(Card? card)
    {
        hover = card;
        UpdateSelection();
    }

    internal (bool Plain, int? Number) Badge(Card card)
    {
        if (!IsActive) return (false, null);
        var keys = Keyboard.Modifiers;
        var (quick, plain) = Host.Settings.Shortcuts(keys);
        // A still-held summon chord must not light the footer on every open.
        var available = keys & ~heldOnOpen;
        var index = quick && (available & (ModifierKeys.Control | ModifierKeys.Alt)) != 0 ? cards.IndexOf(card) : -1;
        var plainKey = Preferences.Modifier(Host.Settings.PlainTextKey);
        return (plain && card.Kind != "image" && (available & plainKey) == plainKey,
            index is >= 0 and < 9 ? index + 1 : null);
    }

    private static T? Ancestor<T>(object? start) where T : DependencyObject
    {
        var node = start as DependencyObject;
        while (node != null && node is not T)
            node = node is Visual or Visual3D ? VisualTreeHelper.GetParent(node) : LogicalTreeHelper.GetParent(node);
        return node as T;
    }

    private void FocusSearch()
    {
        if (!IsPresented || Editing || modal || Draft != null) return;
        var resume = browsingResults;
        SetBrowsingResults(false);
        SearchBox.Focus();
        Keyboard.Focus(SearchBox);
        if (resume) SearchBox.CaretIndex = SearchBox.Text.Length;
    }

    private void CommitSearchInput(object sender, TextCompositionEventArgs e)
    {
        composing = false;
        // A composed character can arrive directly (e.g. dead keys).
        // Forward it once if the event still targets the strip after focus
        // changed. Never reinterpret a Space, key chord or navigation as text.
        if (!IsPresented || !searching || Editing || Draft != null || modal || ActivePreview != null ||
            e.OriginalSource != PanelBody || string.IsNullOrEmpty(e.Text) ||
            e.Text.Any(c => char.IsWhiteSpace(c) || char.IsControl(c)) ||
            (Keyboard.Modifiers & (ModifierKeys.Control | ModifierKeys.Alt | ModifierKeys.Windows)) != 0) return;
        FocusSearch();
        SearchBox.SelectedText = e.Text;
        SearchBox.CaretIndex = SearchBox.Text.Length;
        e.Handled = true;
    }

    // Keep the query and filters mounted while keyboard focus belongs to
    // the results. Restoring a popup must not put the caret back in the box.
    private bool browsingResults;
    private void SetBrowsingResults(bool value)
    {
        if (browsingResults == value) return;
        browsingResults = value;
        if (value) SearchGlass.BorderBrush = Brushes.Transparent;
        else SearchGlass.SetResourceReference(Border.BorderBrushProperty, "SearchRing");
        if (value)
        {
            highlighted = -1;
            HighlightSuggestion();
            SearchBox.Select(SearchBox.CaretIndex, 0);
            HideSearchOverlays();
        }
    }

    private void RestorePanelFocus()
    {
        if (!IsPresented || Editing || modal || Draft != null) return;
        if (searching && browsingResults) Keyboard.Focus(PanelBody);
        else FocusSearch();
    }

    private void WindowMouseDown(object sender, MouseButtonEventArgs e)
    {
        if (FocusDraft()) { e.Handled = true; return; }
        if (BatchOverlay.IsVisible)
        {
            if (!BatchDialog.IsMouseOver) { CloseBatch(); e.Handled = true; }
            return;
        }
        var source = Ancestor<Visual>(e.OriginalSource);
        bool Within(Visual container) => source == container || source != null && container.IsAncestorOf(source);
        if (nameEdit is { } edit)
        {
            if (Within(edit.View == null ? Editor : edit.Field)) return;
            FinishEdit(true);
            e.Handled = true;
            return;
        }
        if (ActivePreview != null)
        {
            var outside = !Within(SearchBorder);
            if (outside && searching) SetBrowsingResults(true);
            ClosePreview();
            if (outside && !Within(ResizeGrip)) { e.Handled = true; return; }
        }
        if (Within(FilterSurface) || Within(Suggestions)) return;
        if (!Within(FilterButton)) FilterPicker.IsOpen = false;
        if (!searching) return;
        if (Within(SearchBorder))
        {
            if (browsingResults)
            {
                FocusSearch();
                UpdateSuggestions();
            }
        }
        else
        {
            SetBrowsingResults(true);
            RestorePanelFocus();
        }
    }

    private void ResumeClick(object sender, RoutedEventArgs e) => Host.Pause(null);
    private void ReturnClick(object sender, RoutedEventArgs e) => SwitchBoard(null);
    private void CommitClick(object sender, RoutedEventArgs e) => FinishEdit(true);
    private void MoreClick(object sender, RoutedEventArgs e) => OpenMore();

    public void AddToStack()
    {
        if (Draft != null || modal || Editing) return;
        var selected = Selected;
        if (selected.Length == 0) { Host.Notice("请先选择卡片"); return; }
        if (!Host.AddToStack(selected)) return;
        if (Host.Settings.KeepPanelOpenAfterAddingToStack)
        {
            ClosePreview();
            StepCard(1, false);
        }
        else Dismiss();
    }

    private async void Deliver(bool plain = false, bool copy = false, int? slotIndex = null,
                               ModifierKeys quickKeys = ModifierKeys.None)
    {
        if (Host.Delivery.Busy || Editing || modal || Draft != null) return;
        var opened = session;
        // Match the visible slot to its ID at key-down. A background refresh
        // must not redirect the shortcut to a newly inserted card. Only wait
        // when the first page or a new search has no usable ordering yet.
        if (!ready)
        {
            var pending = PageLoad;
            await pending;
            if (session != opened || pending != PageLoad || !ready || Host.Delivery.Busy || Editing || modal || Draft != null) return;
        }
        if (!IsPresented) return;
        var slot = slotIndex is int index ? cards.ElementAtOrDefault(index) : null;
        if (slotIndex != null && slot == null) return;
        var ids = slot == null ? Selection.Ids : [slot.Id];
        if (ids.Length == 0) return;
        try
        {
            var dismissed = false;
            bool Current() => !Host.Clearing && (dismissed
                ? session == opened + 1 && !IsVisible
                : session == opened && IsVisible && ready &&
                    (slot != null ? cards.Any(c => c.Id == slot.Id) : Selection.Ids.SequenceEqual(ids)));
            await Host.SendPanelAsync(ids, plain, copy, target, Current, () =>
            {
                Dismiss();
                dismissed = true;
            }, quickKeys);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { Host.Notice(DesktopHost.Describe(ex)); }
    }
}
