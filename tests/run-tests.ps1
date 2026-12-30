# Hooker scenario tests: builds isolated TEST copies of hook.exe and the widget, then runs the
# scenario harness (tests\Harness) against them. Safe to run next to a live Hooker: the test
# copies use their own home folder (registry + sessions), their own widget mutex, and a hidden
# widget, so the installed Hooker and Claude's real session registry are never touched.
#
#   powershell -ExecutionPolicy Bypass -File .\tests\run-tests.ps1                # all scenarios
#   powershell -ExecutionPolicy Bypass -File .\tests\run-tests.ps1 -Filter clear  # names containing "clear"
#   powershell -ExecutionPolicy Bypass -File .\tests\run-tests.ps1 -SelfCheck     # prove the tests catch old bugs
#
# -SelfCheck puts each past bug back into a copy of the code, one at a time, and checks that
# the scenario written for it now FAILS. A bug the tests no longer catch is reported as MISSED.
param([string]$Filter, [switch]$SelfCheck)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$work = Join-Path $env:TEMP 'hooker-tests'

# Replace text in one source file; it must match exactly $count times, so a refactor that moves
# these lines fails loudly here instead of silently testing the wrong thing.
function Edit-Src($dir, $file, $find, $replace, [int]$count = 1) {
    $path = Join-Path $dir $file
    $text = [IO.File]::ReadAllText($path)
    $n = ([regex]::Matches($text, [regex]::Escape($find))).Count
    if ($n -ne $count) { throw "expected $count x '$find' in $file, found $n - update run-tests.ps1" }
    [IO.File]::WriteAllText($path, $text.Replace($find, $replace))
}

# A copy of the sources pointed at the test home, hidden, with the test probe added.
function New-TestSrc($dir) {
    Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force $dir | Out-Null
    Copy-Item (Join-Path $repo 'Directory.Build.props'), (Join-Path $repo 'VERSION') $dir
    Copy-Item (Join-Path $repo 'assets') $dir -Recurse
    foreach ($p in 'shim', 'tray') {
        New-Item -ItemType Directory -Force (Join-Path $dir $p) | Out-Null
        Get-ChildItem (Join-Path $repo $p) -File | Copy-Item -Destination (Join-Path $dir $p)
    }
    $userHome = 'Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)'
    $testHome = 'Environment.GetEnvironmentVariable("HOOKER_TEST_HOME")!'
    Edit-Src $dir 'shim\Program.cs' $userHome $testHome 1
    Edit-Src $dir 'shim\Program.cs' '"Hooker.Widget.SingleInstance"' '"Hooker.Widget.Test.Harness"'
    Edit-Src $dir 'tray\Program.cs' $userHome $testHome 2
    Edit-Src $dir 'tray\Program.cs' '"Hooker.Widget.SingleInstance"' '"Hooker.Widget.Test.Harness"'
    # Hidden (no window pops up); after every sync, report the tiles and take any test clicks.
    # Hiding on the first tick isn't enough: Application.Run shows the form first, so every
    # scenario's widget flashed up on top of whatever you were doing. Refuse to ever show it.
    Edit-Src $dir 'tray\Program.cs' "bool ShouldHideForFullscreen()`n    {" "bool ShouldHideForFullscreen()`n    {`n        if (Environment.GetEnvironmentVariable(`"HOOKER_TEST_HIDDEN`") == `"1`") return true;"
    Edit-Src $dir 'tray\Program.cs' "sealed class WidgetForm : Form`n{" "sealed class WidgetForm : Form`n{`n    protected override void SetVisibleCore(bool value) => base.SetVisibleCore(value && Environment.GetEnvironmentVariable(`"HOOKER_TEST_HIDDEN`") != `"1`");"
    Edit-Src $dir 'tray\Program.cs' "            SyncSessions();`n`n            // Poll the display topology" "            SyncSessions(); TestProbe.Dump(_order, _sessions); TestProbe.Pos(Location, _home); TestProbe.Run(ToggleSession, DismissSession, p => Location = p);`n`n            // Poll the display topology"
    # Nothing in the test copies may still reach the real profile, Claude config or widget.
    foreach ($f in Get-ChildItem $dir -Recurse -Filter *.cs) {
        $hit = Select-String -Path $f.FullName -Pattern 'UserProfile|USERPROFILE|HOMEPATH|HOMEDRIVE|CLAUDE_CONFIG_DIR|Hooker\.Widget\.SingleInstance' |
            Where-Object { -not $_.Line.TrimStart().StartsWith('//') } | Select-Object -First 1
        if ($hit) { throw "test copy still reaches the real profile/widget: $($f.Name):$($hit.LineNumber): $($hit.Line.Trim()) - update run-tests.ps1" }
    }
    Add-Content (Join-Path $dir 'tray\Program.cs') @'

// Test build only (added by tests\run-tests.ps1). Dump: a header "#<widget pid> <tick>", then the
// tiles shown, left to right, one per line: "<tile> on|off working|waiting <count>". Run: clicks
// asked for in cmd.txt, one per line: "toggle <tile>" (left-click), "dismiss <tile>", or
// "move <x> <y>" (something outside Hooker moving the window). Pos: "<x> <y> <homeX> <homeY>"
// in pos.now.
static class TestProbe
{
    static long _ticks;

    public static void Pos(Point loc, Point home)
    {
        try
        {
            var path = Path.Combine(Environment.GetEnvironmentVariable("HOOKER_TEST_HOME")!, "pos.now");
            File.WriteAllText(path + ".tmp", $"{loc.X} {loc.Y} {home.X} {home.Y}");
            File.Move(path + ".tmp", path, true);
        }
        catch { }
    }

    public static void Run(Action<string> toggle, Action<string> dismiss, Action<Point> move)
    {
        try
        {
            var path = Path.Combine(Environment.GetEnvironmentVariable("HOOKER_TEST_HOME")!, "cmd.txt");
            if (!File.Exists(path)) return;
            var lines = File.ReadAllLines(path);
            File.Delete(path);
            foreach (var line in lines)
            {
                var p = line.Split(' ');
                if (p.Length == 3 && p[0] == "move") { move(new Point(int.Parse(p[1]), int.Parse(p[2]))); continue; }
                if (p.Length != 2) continue;
                if (p[0] == "toggle") toggle(p[1]); else if (p[0] == "dismiss") dismiss(p[1]);
            }
        }
        catch { }
    }

    public static void Dump(List<string> order, Dictionary<string, Session> sessions)
    {
        try
        {
            var sb = new System.Text.StringBuilder();
            sb.Append('#').Append(Environment.ProcessId).Append(' ').Append(++_ticks).Append('\n');
            foreach (var t in order)
            {
                sessions.TryGetValue(t, out var s);
                sb.Append(t).Append(s?.Hooking == true ? " on" : " off").Append(s?.Working == true ? " working " : " waiting ")
                  .Append(s?.Count ?? 0).Append('\n');
            }
            var path = Path.Combine(Environment.GetEnvironmentVariable("HOOKER_TEST_HOME")!, "tiles.now");
            File.WriteAllText(path + ".tmp", sb.ToString());
            File.Move(path + ".tmp", path, true);
        }
        catch { }
    }
}
'@
}

function Build($proj, $out) {
    $log = dotnet build $proj -c Release -o $out --nologo -v q 2>&1
    if ($LASTEXITCODE -ne 0) { $log | Write-Host; throw "build failed: $proj" }
}

function Run-Harness($bin, $filter) {
    $a = @('--hook', (Join-Path $bin 'shim\hook.exe'), '--widget', (Join-Path $bin 'tray\HookerWidget.exe'), '--work', (Join-Path $work 'run'))
    if ($filter) { $a += @('--filter', $filter) }
    & (Join-Path $work 'harness\HookerTests.exe') @a
}

# Test processes (widget, fake Claudes, hooks) left running by an interrupted run: a leftover
# test widget holds the test mutex, so the next run's scenarios would quietly test IT. Matched by
# path under the work folder only - never the installed widget.
function Stop-TestProcesses {
    Get-Process -ErrorAction SilentlyContinue |
        Where-Object { try { $_.Path -and $_.Path.StartsWith($work + '\', [StringComparison]::OrdinalIgnoreCase) } catch { $false } } |
        ForEach-Object { try { $_.Kill(); $_.WaitForExit(5000) | Out-Null } catch { } }
}

# One run at a time: two would share the work folder and the test mutex.
New-Item -ItemType Directory -Force $work | Out-Null
try { $lock = [IO.File]::Open((Join-Path $work 'run.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
catch { throw "another test run is in progress (it holds $work\run.lock)" }

$code = 1
try {
Stop-TestProcesses
$src = Join-Path $work 'src'
$bin = Join-Path $work 'bin'
New-TestSrc $src
Remove-Item $bin -Recurse -Force -ErrorAction SilentlyContinue
Build (Join-Path $src 'shim\Shim.csproj') (Join-Path $bin 'shim')
Build (Join-Path $src 'tray\Tray.csproj') (Join-Path $bin 'tray')
Build (Join-Path $PSScriptRoot 'Harness\Harness.csproj') (Join-Path $work 'harness')

if (-not $SelfCheck) {
    Run-Harness $bin $Filter
    $code = $LASTEXITCODE
}
else {

# Each past bug, put back: file, the fixed code, the buggy code, and the scenario that must fail.
$bugs = @(
    @{ Name = 'hook attaches to any listed ancestor (pre-a6f98aa)'; File = 'shim\Program.cs'
       Find = 'if (Read(f) is (string s, long p) && s == sid) pids.Add(p);'; Bug = 'if (Read(f) is (string s, long p)) pids.Add(p);'
       Scenario = 'started inside another' },
    @{ Name = 'hook falls back to any window of its session (closing one wiped the other)'; File = 'shim\Program.cs'
       Find = "                if (pids.Contains(pid)) return pid;`n            }`n            return 0;"; Bug = "                if (pids.Contains(pid)) return pid;`n            }`n            return pids.First();"
       Scenario = 'closing one of two windows' },
    @{ Name = 'one tile per conversation, not per window (pre-7989628)'; File = 'shim\Program.cs'
       Find = 'var tile = owner > 0 ? Sanitize(sid) + "@" + owner : Sanitize(sid);'; Bug = 'var tile = Sanitize(sid);'
       Scenario = 'two windows' },
    @{ Name = 'a session gone from the registry keeps its tile (72a980d)'; File = 'tray\Program.cs'
       Find = 'bool missing = regUsable && !reg.ContainsKey(sid)'; Bug = 'bool missing = false && !reg.ContainsKey(sid)'
       Scenario = 'drops the session' },
    @{ Name = 'hook ignores whether the widget is running'; File = 'shim\Program.cs'
       Find = 'if (!Mutex.TryOpenExisting("Hooker.Widget.Test.Harness", out var widget)) return false;'; Bug = 'if (!Mutex.TryOpenExisting("Hooker.Widget.Test.Harness", out var widget)) return true;'
       Scenario = "widget isn't running" },
    @{ Name = 'hook reads only <pid>.json (shared-process sessions lose autopilot)'; File = 'shim\Program.cs'
       Find = 'foreach (var f in Directory.GetFiles(registryDir, "*.json"))'; Bug = 'foreach (var f in Directory.GetFiles(registryDir, "*.json").Where(f => System.Text.RegularExpressions.Regex.IsMatch(Path.GetFileName(f), @"^\d+\.json$")))'
       Scenario = 'several sessions in one' },
    @{ Name = 'stale hook status beats Claude''s live status (dd24118)'; File = 'tray\Program.cs'
       Find = 'public bool Working => LiveStatus.Length > 0 ? LiveStatus == "busy"'; Bug = 'public bool Working => false ? LiveStatus == "busy"'
       Scenario = 'live status' },
    @{ Name = 'claude -r picker gets a tile (06faeda)'; File = 'tray\Program.cs'
       Find = 'pre.Status.Length == 0) continue;'; Bug = 'pre.Status.Length < 0) continue;'
       Scenario = 'picker' },
    @{ Name = 'killed Claude keeps its tile (06faeda)'; File = 'tray\Program.cs'
       Find = 'if (!ProcessAlive(pid, pidSeen)) { deadAt[file] = written; continue; }'; Bug = ''
       Scenario = 'killed Claude' },
    @{ Name = 'sessions sharing a process seen as /clear swaps every tick (68e8f83)'; File = 'tray\Program.cs'
       Find = 'var key = (kv.Value.File, kv.Value.ProcStart);'; Bug = 'var key = (kv.Value.Pid.ToString(), kv.Value.ProcStart);'
       Find2 = "`n                && !reg.ContainsKey(old))"; Bug2 = ')'
       Scenario = 'several sessions in one' },
    @{ Name = 'sessions sharing a process swapped by torn reads (v1.0.34: tracked by process)'; File = 'tray\Program.cs'
       Find = 'var key = (kv.Value.File, kv.Value.ProcStart);'; Bug = 'var key = (kv.Value.Pid.ToString(), kv.Value.ProcStart);'
       Scenario = 'sharing a process' },
    @{ Name = 'widget start doesn''t wipe switches (08dcbfb)'; File = 'tray\Program.cs'
       Find = "internal static void WipeStates()`n    {"; Bug = "internal static void WipeStates()`n    {`n        return;"
       Scenario = "widget isn't running" },
    @{ Name = '/clear drops autopilot (3f1a72e)'; File = 'tray\Program.cs'
       Find = 'if (fresh && start == "clear" && sw.WasOn && st == null)'; Bug = 'if (false && fresh && start == "clear" && sw.WasOn && st == null)'
       Scenario = '/clear keeps the tile' },
    @{ Name = 'a torn registry read forgets the window before /clear'; File = 'tray\Program.cs'
       Find = 'if (n >= RegMissesToPrune) { _fileSid.Remove(key);'; Bug = 'if (n >= 1) { _fileSid.Remove(key);'
       Scenario = 'tore just before' },
    @{ Name = 'Remember restores per conversation, not per window'; File = 'tray\Program.cs'
       Find = "bool restore = _userSet.TryGetValue(sid, out var mine) ? mine`n                         : _remember && (_knownTiles.Contains(sid) ? _lastOn.Contains(sid) : _rememberedAtStart.Contains(sid));"
       Bug = 'bool restore = _remember && _remembered.ContainsKey(SidOf(sid));'
       Scenario = 'each window gets its own' },
    @{ Name = 'Remember overrides a click in a new window''s first seconds (v1.0.34)'; File = 'tray\Program.cs'
       Find = '_userSet.TryGetValue(sid, out var mine) ? mine'; Bug = '_userSet.TryGetValue(sid, out var mine) && false ? mine'
       Scenario = 'first seconds' },
    @{ Name = 'saved on-windows count as on without Remember'; File = 'tray\Program.cs'
       Find = '                        foreach (var sid in c.OnTiles ?? new List<string>())'; Bug = "                        }`n                        {`n                        foreach (var sid in c.OnTiles ?? new List<string>())"
       Scenario = 'without Remember' },
    @{ Name = 'no miss budget: one torn read evicts a tile'; File = 'tray\Program.cs'
       Find = 'const int RegMissesToPrune = 15;'; Bug = 'const int RegMissesToPrune = 1;'
       Scenario = 'tore just before' },
    @{ Name = 'an unreadable registry evicts every tile'; File = 'tray\Program.cs'
       Find = 'usable = files.Length == 0 || parsed > 0;'; Bug = 'usable = true;'
       Scenario = 'unreadable' },
    @{ Name = 'dismissals forgotten on a widget restart'; File = 'tray\Program.cs'
       Find = 'SafeTileId(sid)) _dismissed.Add(sid);'; Bug = 'SafeTileId(sid)) { }'
       Scenario = 'dismissed window' },
    @{ Name = 'hook write lost while the widget reads the file (v1.0.34)'; File = 'shim\Program.cs'
       Find = 'catch (Exception e) when ((e is IOException or UnauthorizedAccessException) && i < 20)'; Bug = 'catch (Exception e) when ((e is IOException or UnauthorizedAccessException) && i < 0)'
       Scenario = 'while the widget reads' },
    @{ Name = 'auto-compact switches autopilot off'; File = 'shim\Program.cs'
       Find = 'bool fresh = source is not ("clear" or "compact");'; Bug = 'bool fresh = source is not "clear";'
       Scenario = 'compact' },
    @{ Name = 'AskUserQuestion auto-answered on autopilot'; File = 'shim\Program.cs'
       Find = 'if (tool == "AskUserQuestion") { SetStatus("waiting"); break; }'; Bug = 'if (false) { SetStatus("waiting"); break; }'
       Scenario = 'AskUserQuestion' },
    @{ Name = 'a click before a new window''s SessionStart is lost without Remember'; File = 'tray\Program.cs'
       Find = 'if (st == null && restore && NowMs() - _tileSince[sid] < RestoreWindowMs)'; Bug = 'if (st == null && _remember && restore && NowMs() - _tileSince[sid] < RestoreWindowMs)'
       Scenario = 'before its SessionStart' },
    @{ Name = 'a reopened conversation goes to the end of the strip'; File = 'tray\Program.cs'
       Find = 'int at = alone ? SlotFor(sid) : -1;'; Bug = 'int at = -1;'
       Scenario = 'old slot' },
    @{ Name = 'slots forgotten on a widget restart'; File = 'tray\Program.cs'
       Find = 'foreach (var sid in c.Slots is { Count: > 0 } ? c.Slots : _order.Select(SidOf).ToList())'; Bug = 'foreach (var sid in _order.Select(SidOf).ToList())'
       Scenario = 'old slot' },
    @{ Name = 'a stale entry judged by whatever holds its pid now (reboot ghost)'; File = 'tray\Program.cs'
       Find = 'if (!pidSeen.ContainsKey(pid) && (rec ?? Recorded(tile)) is { } hooked) pidSeen[pid] = hooked;'; Bug = ''
       Scenario = 'stale registry entry' },
    @{ Name = 'hook doesn''t record its Claude process'; File = 'shim\Program.cs'
       Find = '(m.exe, m.created) = self ?? ("", 0);'; Bug = ''
       Scenario = 'stale registry entry' },
    @{ Name = 'dead entries forgotten on a widget restart'; File = 'tray\Program.cs'
       Find = '&& kv.Value > 0) _deadAt[kv.Key] = kv.Value;'; Bug = '&& kv.Value < 0) _deadAt[kv.Key] = kv.Value;'
       Scenario = 'stale registry entry' },
    @{ Name = 'an out-of-date process record hides a live window'; File = 'tray\Program.cs'
       Find = 'if (rec == null && (written == 0 || written == was)) continue;'; Bug = 'if (written == 0 || written == was) continue;'
       Scenario = 'earlier process' },
    @{ Name = 'a widget moved by something else stays where it was pushed'; File = 'tray\Program.cs'
       Find = 'if (_homeSet && !_moved && Location != _home && HomeFitsSomeScreen())'; Bug = 'if (false)'
       Scenario = 'moved by something else' },
    @{ Name = 'usage repeated on every tool call'; File = 'shim\Program.cs'
       Find = 'if (seen == whole.ToString()) return null;'; Bug = ''
       Scenario = 'once per whole percent' },
    @{ Name = 'usage rounds down (65.5% told as 65%)'; File = 'shim\Program.cs'
       Find = 'Math.Round(pct, MidpointRounding.AwayFromZero)'; Bug = 'Math.Floor(pct)'
       Scenario = 'once per whole percent' },
    @{ Name = 'a week that already reset still reported'; File = 'shim\Program.cs'
       Find = 'if (resets <= DateTimeOffset.UtcNow.ToUnixTimeSeconds()) return null;'; Bug = ''
       Scenario = 'missing or bad file' },
    @{ Name = 'usage not told again after a compact or resume'; File = 'shim\Program.cs'
       Find = "tell it again on its next tool call.`n            try { File.Delete(usageSeen); } catch { }"; Bug = 'tell it again on its next tool call.'
       Scenario = 'resume or compact' },
    @{ Name = 'hook exits non-zero'; File = 'shim\Program.cs'
       Find = "return 0;`n`n// Which Claude process"; Bug = "return 1;`n`n// Which Claude process"
       Scenario = 'fresh session' }
)

# Baseline: every scenario a bug points at must PASS on the real code first - one that already
# fails would make every mutation look "caught".
foreach ($s in ($bugs | ForEach-Object { $_.Scenario } | Select-Object -Unique)) {
    $out = Run-Harness $bin $s
    if ($LASTEXITCODE -ne 0) { $out | Write-Host; throw "baseline: scenario '$s' doesn't pass on the unchanged code (exit $LASTEXITCODE)" }
}
Write-Host "baseline: every targeted scenario passes on the unchanged code`n"

$missed = 0
foreach ($b in $bugs) {
    $mdir = Join-Path $work 'mutant'
    Remove-Item $mdir -Recurse -Force -ErrorAction SilentlyContinue
    Copy-Item $src $mdir -Recurse
    Edit-Src $mdir $b.File $b.Find $b.Bug
    if ($b.Find2) { Edit-Src $mdir $b.File $b.Find2 $b.Bug2 }
    $mbin = Join-Path $work 'mutant-bin'
    Remove-Item $mbin -Recurse -Force -ErrorAction SilentlyContinue
    Copy-Item $bin $mbin -Recurse
    $proj = if ($b.File -like 'shim*') { 'shim\Shim.csproj' } else { 'tray\Tray.csproj' }
    Build (Join-Path $mdir $proj) (Join-Path $mbin (Split-Path $proj -Parent))
    $out = Run-Harness $mbin $b.Scenario
    # 1 = a scenario failed (caught); 0 = all passed (missed); anything else (3 = no scenario
    # matched, 2 = bad arguments) is a broken self-check, not a result.
    if ($LASTEXITCODE -eq 1) { Write-Host "caught   $($b.Name)" }
    elseif ($LASTEXITCODE -eq 0) { $missed++; Write-Host "MISSED   $($b.Name)"; $out | Write-Host }
    else { $out | Write-Host; throw "self-check broken for '$($b.Name)' (harness exit $LASTEXITCODE)" }
    Stop-TestProcesses
}
Write-Host "`n$($bugs.Count - $missed)/$($bugs.Count) old bugs caught"
$code = if ($missed -eq 0) { 0 } else { 1 }
}
}
finally {
    Stop-TestProcesses
    $lock.Dispose()
}
exit $code
