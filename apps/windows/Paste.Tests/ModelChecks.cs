using System.IO;
using System.Windows.Input;

namespace Paste.Tests;

internal static partial class Program
{
    private static void ModelChecks(Engine engine)
    {
        var a = engine.Capture(Sample(engine, "测试甲")).Card!;
        var b = engine.Capture(Sample(engine, "测试乙")).Card!;
        var c = engine.Capture(Sample(engine, "测试丙")).Card!;
        Card[] cards = [a, b, c];
        var selection = new Selection();
        selection.Single(c.Id);
        selection.Toggle(a.Id);
        Check(selection.Ids.SequenceEqual([c.Id, a.Id]), "Ctrl-click order");
        selection.Reconcile([b, a, c], 0, false, b.Id);
        Check(selection.Ids.SequenceEqual([c.Id, a.Id]) && selection.Focus == a.Id, "arrival preserves multi-selection");
        selection.Toggle(a.Id);
        selection.Extend(a.Id, cards);
        Check(selection.Ids.SequenceEqual([a.Id, b.Id, c.Id]) && selection.Focus == a.Id, "reverse range");
        selection.Reconcile([b, c], 0, false, null);
        Check(selection.Focus == c.Id && selection.Ids.SequenceEqual([b.Id, c.Id]), "fallback after deletion");
        selection.Single(b.Id);
        selection.Reconcile(cards, 0, false, a.Id);
        Check(selection.Focus == a.Id, "follow capture");
        var filters = new Filters();
        filters.Toggle(new("kind", "image", "图片"));
        filters.Toggle(new("board", "one", "团队"));
        filters.Toggle(new("board", "two", "产品"));
        filters.Toggle(new("app", "work.exe", "工作"));
        var filter = filters.Search(" 审批 ");
        Check(filter is { BoardId: "two", Query: "审批", Apps: ["work.exe"], Types: ["image"] } &&
              filters.Tokens.Count == 3, "combined filters");
        filters.Pop();
        Check(filters.Suggestions("text", [], []).Single().Id == "text", "English suggestion");

        var suggest = new Filters();
        Check(suggest.Suggestions(" 截图 ", [], []).Single().Id == "image" &&
              suggest.Suggestions("URL", [], []).Single().Id == "link", "localized filter aliases");
        SourceApp[] apps = [new("notepad.exe", "记事本", 6), new("code.exe", "Visual Studio Code", 4),
            new("empty.exe", "", 1), new("", "Empty", 1)];
        Check(suggest.Suggestions("stu", [], apps).Single().Match("stu") == 7 &&
            suggest.Suggestions("notep", [], apps).Single().Id == "notepad.exe" &&
            suggest.Suggestions("tud", [], apps).Length == 0 && suggest.Suggestions("Empty", [], apps).Length == 0,
            "source matching uses words or executable prefixes and skips unnamed sources");
        Check(suggest.Suggestions("图", [new("b", "参考图", "blue", 0, 0)], [new("paint.exe", "图画", 1)])
            .Select(t => t.Category).SequenceEqual(["board", "kind", "app"]), "board, type, then application suggestions");
        Check(suggest.Suggestions("文", Enumerable.Range(0, 12).Select(i => new Pinboard($"g{i}", $"文档 {i}", "red", i, 0)), [])
            .Length == 8, "limit suggestion rows to eight");
        var prefs = engine.State().Settings;
        var alt = ModifierKeys.Alt;
        var shift = ModifierKeys.Shift;
        var ctrl = ModifierKeys.Control;
        Check(prefs.Shortcuts(alt) == (true, false) && prefs.Shortcuts(shift) == (false, true) &&
              prefs.Shortcuts(alt | shift) == (true, true) && prefs.Shortcuts(ctrl) == (true, false) &&
              prefs.Shortcuts(ctrl | alt) == (false, false), "default shortcuts and no AltGr interception");
        Check((prefs with { PlainTextKey = "option" }).Shortcuts(alt) == (false, true) &&
            (prefs with { QuickPasteModifier = "control" }).Shortcuts(alt) == (false, false),
            "alternate shortcut respects custom bindings");

        var queue = new StackSession();
        queue.Toggle();
        Check(queue.Running && queue.Entries.Count == 0 && !queue.CanSend, "empty opening");
        var first = queue.Reserve();
        queue.Add([b, a]);
        Check(!queue.CanSendAll && !queue.CanSend, "pending head");
        queue.Resolve(first, a);
        Check(queue.Entries.Select(e => e.Card).SequenceEqual([a, b, a]), "ordered duplicate copies");
        var send = queue.Begin(false, false)!;
        Check(queue.Begin(false, false) == null, "one outstanding delivery");
        queue.Complete(send, DeliveryResult.Sent);
        Check(queue.Entries.First().Card == b && queue.CanUndo, "dequeue once");
        queue.Restore();
        queue.Move(first, 1);
        queue.Reverse();
        Check(queue.Entries.Select(e => e.Card).SequenceEqual([a, a, b]), "move and reverse");
        var all = queue.Begin(true, true)!;
        queue.Complete(all, DeliveryResult.Copied);
        Check(queue.Ready == 3 && queue.Advance && !queue.CanSend, "manual confirmation");
        queue.Confirm();
        Check(queue.Phase == StackPhase.Completed && queue.CanUndo, "completed state");
        queue.Restore();
        Check(queue.Running && queue.Ready == 3, "undo complete batch");
        queue.Pause();
        queue.Add([c]);
        Check(queue.Phase == StackPhase.Paused && queue.Reserve() == 0 && queue.Ready == 4, "paused manual append");
        queue.Toggle();
        var old = queue.References();
        queue.Add([a]);
        queue.Reconcile(old, [b.Id, c.Id]);
        Check(queue.Ready == 3 && !queue.CanSend && queue.Entries[^1].Card == a, "stale liveness results");
        queue.End();
        Check(queue.Entries.Count == 0 && !queue.CanUndo, "end drops all references");
        queue.Add([a]);
        var request = queue.Begin(false, false)!;
        queue.Complete(request, null, "missing");
        Check(queue.Retry == request && queue.Ready == 1, "failure preserves queue");
        queue.Remove(queue.Entries[0].Token);
        Check(queue.Retry == null && queue.Running && queue.CanUndo, "remove to empty");
        queue.Restore();
        var stale = queue.Begin(false, false)!;
        queue.Pause();
        queue.Complete(stale, DeliveryResult.Sent);
        Check(queue.Ready == 1 && !queue.Running, "late send after pause");
        queue.Toggle();
        queue.Add([b]);
        var batch = queue.Begin(true, false)!;
        queue.Complete(batch, null, "missing file");
        queue.Add([c]);
        var retry = queue.Begin(false, false, retry: true)!;
        Check(retry.Ids.SequenceEqual([a.Id, b.Id]), "retry excludes newer copies");
        queue.Complete(retry, DeliveryResult.Sent);
        Check(queue.Entries is [{ Card: var head }] && head == c, "retry preserves new tail");
        var copy = queue.Reserve();
        queue.InvalidatePreviousCopies(c.Id);
        queue.Resolve(copy, c);
        Check(queue.Entries is [{ Card: null, Pending: false }, { Card: not null }], "deleted entry never revives");
        queue.InvalidatePreviousCopies(a.Id);
        Check(!queue.CanUndo, "deletion revokes batch undo");

        foreach (var stop in Retention.Stops)
            Check(engine.Save(new { retention_policy = Retention.Policy(stop.Days) }).RetentionDays == stop.Days, "retention " + stop.Label);
        Check(Shortcut.Parse("Ctrl+Shift+V").Key == Key.V && Shortcut.Parse("Alt+2").ToString() == "Alt+2", "shortcut round trip");
        foreach (var invalid in new[] { "Ctrl+C", "Ctrl+V", "Shift+K", "Ctrl+Ctrl+P", "Alt+Home" })
        {
            try { Shortcut.Parse(invalid); throw new Exception("accepted " + invalid); }
            catch (ArgumentException) { count++; }
        }
        var dir = engine.DirectoryPath;
        engine.Save(new { shortcut = "Ctrl+Alt+O", retention_policy = Retention.Policy(3), link_previews = false });
        using var second = new Engine(dir);
        Check(second.State().Settings is { RetentionDays: 3, Shortcut: "Ctrl+Alt+O", LinkPreviews: false }, "reopen database");
        engine.Save(new { shortcut = (string?)null });
        Check(second.State().Settings.Shortcut == null, "reset persisted");

        engine.Save(new { auto_check_updates = false, skipped_update_version = "1.2.0" });
        Check(second.State().Settings is { AutoCheckUpdates: false, SkippedUpdateVersion: "1.2.0" }, "update settings persisted");
        engine.Save(new { auto_check_updates = true, skipped_update_version = (string?)null });
        Check(second.State().Settings is { AutoCheckUpdates: true, SkippedUpdateVersion: null }, "update settings reset");

        using var updateDir = new Scratch();
        var fakeExe = Path.Combine(updateDir.Path, "Plio.exe");
        var stagedExe = fakeExe + ".update.exe";
        File.WriteAllText(fakeExe, "old-binary");
        File.WriteAllText(stagedExe, "new-binary");
        Check(WindowsAppInstaller.CanInstallInPlace(fakeExe, out _), "writable exe directory allows in-place update");

        string? launchedPath = null;
        IReadOnlyList<string>? launchedArgs = null;
        WindowsAppInstaller.SwapAndRelaunch(fakeExe, stagedExe, ["--background"], (path, args) =>
        {
            launchedPath = path;
            launchedArgs = args;
        });
        Check(launchedPath == fakeExe && launchedArgs?.SequenceEqual(["--background"]) == true, "swap preserves exe name and args");
        Check(File.ReadAllText(fakeExe) == "new-binary" && File.ReadAllText(fakeExe + ".old") == "old-binary", "swap keeps backup until next launch");
        WindowsAppInstaller.CleanupPreviousArtifacts(fakeExe);
        Check(!File.Exists(fakeExe + ".old"), "cleanup removes old backup");

        // Failed launch rolls back to previous binary.
        File.WriteAllText(stagedExe, "broken-binary");
        var rolledBack = false;
        try
        {
            WindowsAppInstaller.SwapAndRelaunch(fakeExe, stagedExe, [], (_, _) => throw new InvalidOperationException("boom"));
        }
        catch (InvalidOperationException) { rolledBack = true; }
        Check(rolledBack && File.ReadAllText(fakeExe) == "new-binary", "failed relaunch restores previous executable");
    }
}
