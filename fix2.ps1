# ===== FIX 2: GUI smoke test - avoid the mouse feedback loop on a real desktop =====
# RemoteCare - run from the remotecare folder (PowerShell 5.1 or 7+)
$ErrorActionPreference = "Stop"
function W([string]$Path, [string]$Text) {
    $full = Join-Path (Get-Location) $Path
    $dir = Split-Path $full -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if ($Text.Length -gt 0) { $Text = $Text.Replace("`r`n", "`n") + "`n" }
    [System.IO.File]::WriteAllText($full, $Text, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "created $Path"
}
function PatchFile([string]$Path, [string]$Old, [string]$New) {
    $full = Join-Path (Get-Location) $Path
    $text = [System.IO.File]::ReadAllText($full).Replace("`r`n", "`n")
    $Old = $Old.Replace("`r`n", "`n"); $New = $New.Replace("`r`n", "`n")
    if ($text.Contains($New)) { Write-Host "already patched $Path"; return }
    if (-not $text.Contains($Old)) { throw "patch target not found in $Path - is the previous part installed?" }
    [System.IO.File]::WriteAllText($full, $text.Replace($Old, $New), (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "patched $Path"
}

$o = @'
    rd = RemoteDesktopWindow(bridge, conn, control=True)
    rd.show()
    wait(lambda: rd.canvas.fb is not None)
    pump(2)
    shot(rd, "06_remote_desktop")
    # click in the middle of the remote screen -> remote mouse must move there
    c = rd.canvas
    r = c.target_rect()
    QTest.mouseMove(c, QPoint(int(r.x() + r.width() * 0.3), int(r.y() + r.height() * 0.6)))
    QTest.mouseClick(c, Qt.LeftButton, Qt.NoModifier, QPoint(int(r.x() + r.width() * 0.3),
                                                              int(r.y() + r.height() * 0.6)))
    pump(1.0)
    from pynput.mouse import Controller
    import mss
    with (mss.MSS() if hasattr(mss, "MSS") else mss.mss()) as s:
        m = s.monitors[1]
    pos = Controller().position
    exp = (m["left"] + 0.3 * m["width"], m["top"] + 0.6 * m["height"])
    print("remote mouse", pos, "expected ~", exp)
    assert abs(pos[0] - exp[0]) < 6 and abs(pos[1] - exp[1]) < 6
'@
$n = @'
    # Console and agent share this desktop, so the agent moves the REAL mouse. If the real
    # cursor landed on the remote-desktop canvas, the console would forward that position back
    # ("hall of mirrors"). Keep the window in the bottom-right corner and target the top-left.
    from pynput.mouse import Controller
    import mss
    with (mss.MSS() if hasattr(mss, "MSS") else mss.mss()) as s:
        m = s.monitors[1]
    Controller().position = (m["left"] + 5, m["top"] + 5)
    rd = RemoteDesktopWindow(bridge, conn, control=True)
    ag = app.primaryScreen().availableGeometry()
    rd.resize(640, 420)
    rd.move(ag.right() - 680, ag.bottom() - 480)
    rd.show()
    wait(lambda: rd.canvas.fb is not None)
    pump(2)
    shot(rd, "06_remote_desktop")
    # click near the top-left of the remote screen -> the remote mouse must move there
    c = rd.canvas
    r = c.target_rect()
    fx, fy = 0.1, 0.15
    QTest.mouseMove(c, QPoint(int(r.x() + r.width() * fx), int(r.y() + r.height() * fy)))
    QTest.mouseClick(c, Qt.LeftButton, Qt.NoModifier, QPoint(int(r.x() + r.width() * fx),
                                                              int(r.y() + r.height() * fy)))
    pump(1.0)
    pos = Controller().position
    exp = (m["left"] + fx * m["width"], m["top"] + fy * m["height"])
    print("remote mouse", pos, "expected ~", exp)
    assert abs(pos[0] - exp[0]) < 6 and abs(pos[1] - exp[1]) < 6
'@
PatchFile 'tests\gui_smoke.py' $o $n

Write-Host "FIX 2: GUI smoke test - avoid the mouse feedback loop on a real desktop - done" -ForegroundColor Green
