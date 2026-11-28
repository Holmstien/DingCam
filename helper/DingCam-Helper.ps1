# DingCam helper: the PC side of the DingCam addon. Runs hidden in the background while you're signed in to Windows.
# By Holmstein (built with Claude). https://github.com/Holmstien/DingCam
# The DingCam addon:
#   - on a level-up, boss kill or rare kill takes a .tga screenshot 0.5 s later. That is the "save a clip" signal:
#     your own screenshots are .jpg, so they never trigger anything.
#   - on a level-up also takes a normal .jpg 5 s after the ding (the "You've Reached Level N" banner).
#   - takes normal .jpg shots for blue/purple loot (tooltip flash) and the first visit to each zone.
#   - logs everything in its SavedVariables (written at logout or /reload).
# This helper:
#   1. Sees the .tga, waits 5 s (25 s for the level 60 "big moment"), then saves a clip with your recorder:
#      NVIDIA or AMD Instant Replay (presses its save hotkey), or OBS's Replay Buffer (asks OBS over its WebSocket,
#      on this PC only). The clip is hard-linked into Level-ups\_New.
#   2. Moves the .tga out of Screenshots into Instant\_New, converted to .jpg.
#   3. Copies the banner .jpg (4-5.5 s after the .tga) into Banner\_New. The original stays in Screenshots.
#   4. When the SavedVariables update, files everything per character:
#      dings  -> Level-ups / Instant / Banner \<Char>\Level NN - Zone - 1d 4h played - <time>
#      bosses -> Bosses\<Char>\<Boss> - <Zone> - <time>  (clip + instant shot), rares -> Rares\<Char>\...
#      loot   -> Loot\<Char>\<Item> - <Zone> - <time>.jpg, zones -> Zones\<Char>\<Zone> - Level NN - <time>.jpg (copies)
#      A moment whose clip, screenshot or banner is switched off in the addon (noclip / noshot / nobanner) gets only
#      what was kept: without a clip, its normal screenshots are filed by time, like loot and zone shots.
#      Session Recap (built into the addon since 1.3.0): the diary is exported to Diary\<Char>.txt.
#      Optional companion addon, if installed: DingCam Extras (Moments, Zones arrival clips, Flight paths,
#      Professions, Quests, a partner's dings).
# Your own screenshots are never moved, renamed or deleted.
#
# Settings: %APPDATA%\DingCam\settings.json (created on first run). Every value left blank is found automatically.
# Log:      %LOCALAPPDATA%\DingCam\dingcam.log
param(
    [switch]$Once,        # fire a single save immediately and exit (for testing)
    [switch]$Check,       # print what was found (folders, hotkey, Instant Replay, addon) as JSON and exit; used by the installer
    [string]$Settings     # use another settings file (for testing); default %APPDATA%\DingCam\settings.json
)

$Version = '1.0.0-dev'

# ---------------------------------------------------------------- settings
if (-not $Settings) { $Settings = Join-Path $env:APPDATA 'DingCam\settings.json' }
# The log sits in %LOCALAPPDATA%\DingCam, or next to a settings file given with -Settings (test runs stay separate).
$dataDir = if ($PSBoundParameters.ContainsKey('Settings')) { Split-Path ([IO.Path]::GetFullPath($Settings)) } else { Join-Path $env:LOCALAPPDATA 'DingCam' }
New-Item -ItemType Directory -Force $dataDir | Out-Null
$log = Join-Path $dataDir 'dingcam.log'

function Log($m) {
    if ((Test-Path $log) -and (Get-Item $log).Length -gt 1MB) { Move-Item $log ($log -replace '\.log$', '.old.log') -Force }
    Add-Content -Path $log -Value ("{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $m)
}

if (-not (Test-Path $Settings)) {
    New-Item -ItemType Directory -Force (Split-Path $Settings) | Out-Null
    $default = [ordered]@{
        _help         = 'Leave a value empty ("") and DingCam finds it automatically. Restart the helper after editing.'
        WowFolder     = ''   # the World of Warcraft folder (the one containing _retail_, _classic_, ...)
        JourneyFolder = ''   # where your clips and pictures are filed; empty = Videos\DingCam Journey
        Recorder      = ''   # "nvidia", "amd" or "obs"; empty = OBS when it's open with its Replay Buffer on, else your graphics card's
        ClipFolder    = ''   # where the recorder saves clips; empty = its own folder (NVIDIA's setting, Videos\Radeon ReLive, or what OBS reports)
        SaveHotkey    = ''   # e.g. "Alt+F10"; empty = NVIDIA's own hotkey or AMD's Ctrl+Shift+S; "none" = never press
        ObsPort       = ''   # OBS WebSocket port; empty = read from OBS's settings (usually 4455)
        ObsPassword   = ''   # OBS WebSocket password; empty = read from OBS's settings
    }
    [IO.File]::WriteAllText($Settings, ($default | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
}
$cfg = Get-Content $Settings -Raw | ConvertFrom-Json

# The World of Warcraft folder: the setting, else where Battle.net says it installed it, else the usual places.
function Find-WowFolder {
    $cands = @()
    $db = Join-Path $env:ProgramData 'Battle.net\Agent\product.db'
    if (Test-Path $db) {
        $s = [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($db))
        $cands += [regex]::Matches($s, '[A-Za-z]:[\\/][ -~]{3,200}') | % { if ($_.Value -match '^(.*?World of Warcraft)') { $Matches[1] -replace '/', '\' } }
    }
    foreach ($d in [IO.DriveInfo]::GetDrives() | ? { $_.DriveType -eq 'Fixed' -and $_.IsReady }) {
        foreach ($rel in 'Program Files (x86)\World of Warcraft', 'Program Files\World of Warcraft', 'World of Warcraft', 'Games\World of Warcraft') {
            $cands += Join-Path $d.RootDirectory.FullName $rel
        }
    }
    foreach ($c in $cands) { if (Get-ChildItem $c -Directory -Filter '_*_' -ErrorAction SilentlyContinue) { return $c } }
    $null
}

$wow     = if ($cfg.WowFolder) { $cfg.WowFolder } else { Find-WowFolder }
$journey = if ($cfg.JourneyFolder) { $cfg.JourneyFolder } else { Join-Path ([Environment]::GetFolderPath('MyVideos')) 'DingCam Journey' }
$nvSettings = "$env:LOCALAPPDATA\NVIDIA Corporation\NVIDIA Overlay\ShareSettings.json"
$obsWsConfig = "$env:APPDATA\obs-studio\plugin_config\obs-websocket\config.json"
$gpu = (Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | % Name) -join ' | '

# ---------------------------------------------------------------- recorders
# OBS's WebSocket server (OBS > Tools > WebSocket Server Settings): port and password from DingCam's settings, else from
# OBS's own settings file so nothing needs copying. Only ever used to talk to OBS on this PC (127.0.0.1).
function Get-ObsConfig {
    $j = $null; try { $j = Get-Content $obsWsConfig -Raw -ErrorAction Stop | ConvertFrom-Json } catch { }
    [pscustomobject]@{
        Enabled  = [bool]($j -and $j.server_enabled) -or [bool]$cfg.ObsPort
        Port     = if ($cfg.ObsPort) { [int]$cfg.ObsPort } elseif ($j -and $j.server_port) { [int]$j.server_port } else { 4455 }
        Password = if ($cfg.ObsPassword) { [string]$cfg.ObsPassword } elseif ($j -and $j.auth_required) { [string]$j.server_password } else { '' }
    }
}

# The graphics card's own recorder.
function Get-GpuRecorder {
    if ((Test-Path $nvSettings) -or $gpu -match 'NVIDIA') { 'nvidia' } elseif ($gpu -match 'AMD|Radeon') { 'amd' } else { 'none' }
}

# Which recorder saves the clips: the setting, else OBS while it's open with its WebSocket server on, else the
# graphics card's. (When OBS is open but its Replay Buffer is off, Save-Clip falls back to the graphics card.)
function Get-Recorder {
    if ($cfg.Recorder) { return ([string]$cfg.Recorder).ToLower() }
    if ((Get-Process obs64 -ErrorAction SilentlyContinue) -and (Get-ObsConfig).Enabled) { return 'obs' }
    Get-GpuRecorder
}

function Get-RecName($rec) {
    switch ($rec) { 'nvidia' { 'NVIDIA Instant Replay' } 'amd' { 'AMD Instant Replay' } 'obs' { 'OBS Replay Buffer' } default { 'no recorder' } }
}

# What to tell the player when no clip appeared.
function Get-FixText($rec) {
    switch ($rec) {
        'nvidia' { 'Press Alt+Z and turn Instant Replay on.' }
        'amd'    { 'Open AMD Software (Alt+R) > Record & Stream and turn Instant Replay on.' }
        'obs'    { 'In OBS, click "Start Replay Buffer" (it needs Settings > Output > Replay Buffer enabled).' }
        default  { 'No NVIDIA, AMD or OBS recorder was found. See the DingCam settings file.' }
    }
}

# Where the recorder saves clips (searched after a hotkey save): the setting, else the recorder's own folder.
function Get-ClipFolder($rec) {
    if ($cfg.ClipFolder) { return [string]$cfg.ClipFolder }
    $videos = [Environment]::GetFolderPath('MyVideos')
    if ($rec -eq 'nvidia') {   # the NVIDIA app / GeForce Experience keep it in the registry
        try {
            $v = (Get-ItemProperty 'HKCU:\Software\NVIDIA Corporation\Global\ShadowPlay\NVSPCAPS' -ErrorAction Stop).DefaultPathW
            if ($v -is [byte[]]) { $p = [Text.Encoding]::Unicode.GetString($v).TrimEnd([char]0); if ($p -and (Test-Path $p)) { return $p } }
        } catch { }
    }
    if ($rec -eq 'amd') { $p = Join-Path $videos 'Radeon ReLive'; if (Test-Path $p) { return $p } }   # AMD Software's default
    $videos
}

$clipRoot    = Join-Path $journey 'Level-ups'   # one subfolder per character
$bannerRoot  = Join-Path $journey 'Banner'
$instantRoot = Join-Path $journey 'Instant'     # the 0.5 s glow shots
$lootRoot    = Join-Path $journey 'Loot'
$bossRoot    = Join-Path $journey 'Bosses'
$rareRoot    = Join-Path $journey 'Rares'
$zoneRoot    = Join-Path $journey 'Zones'
$gearRoot    = Join-Path $journey 'Gear'        # character panel at level 1 and every 10 levels
$momentRoot  = Join-Path $journey 'Moments'       # DingCam Extras: Clip that!, first mount, clutch survivals
$flightRoot  = Join-Path $journey 'Flight paths'
$profRoot    = Join-Path $journey 'Professions'
$questRoot   = Join-Path $journey 'Quests'
$diaryRoot   = Join-Path $journey 'Diary'          # Session Recap diary (DingCamDiary), one text file per character
$pendingName = '_New (filed at logout or reload)'

# One helper per settings file (a test copy with its own settings can run next to the real one).
$mutexName = if ($PSBoundParameters.ContainsKey('Settings')) { 'Local\DingCamHelper-' + ($Settings -replace '[^A-Za-z0-9]', '_') } else { 'Local\DingCamHelper' }
if (-not $Check) {
    $mutex = New-Object Threading.Mutex($false, $mutexName)
    if (-not $mutex.WaitOne(0)) { exit }   # already running
}

if (-not $wow -and -not $Check) {
    Log 'World of Warcraft folder not found. Set "WowFolder" in the settings file, then restart the helper.'
    exit 1
}

Add-Type -Namespace DingCam -Name Keys -MemberDefinition @'
[DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
[DllImport("user32.dll")] public static extern uint MapVirtualKey(uint code, uint mapType);
[DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vk);
'@

# WoW's .tga screenshot -> .jpg (uncompressed or RLE, 24 or 32 bit), so no outside converter is needed.
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System; using System.IO; using System.Drawing; using System.Drawing.Imaging; using System.Runtime.InteropServices;
namespace DingCam {
public static class Tga {
    public static void ToJpeg(string src, string dst, long quality) {
        byte[] d = File.ReadAllBytes(src);
        int idLen = d[0], cmapType = d[1], type = d[2];
        int cmapLen = d[5] | (d[6] << 8), cmapDepth = d[7];
        int w = d[12] | (d[13] << 8), h = d[14] | (d[15] << 8), bpp = d[16], desc = d[17];
        if (cmapType != 0 || (type != 2 && type != 10) || (bpp != 24 && bpp != 32))
            throw new NotSupportedException("TGA type " + type + ", " + bpp + " bit");
        int bp = bpp / 8, pos = 18 + idLen + cmapLen * ((cmapDepth + 7) / 8), n = w * h, i = 0;
        byte[] px = new byte[n * 4];
        while (i < n) {
            int count = 1; bool repeat = false;
            if (type == 10) { int hdr = d[pos++]; count = (hdr & 0x7f) + 1; repeat = (hdr & 0x80) != 0; }
            for (int k = 0; k < count && i < n; k++, i++) {
                int s = repeat ? pos : pos + k * bp;
                px[i * 4] = d[s]; px[i * 4 + 1] = d[s + 1]; px[i * 4 + 2] = d[s + 2]; px[i * 4 + 3] = 255;
            }
            pos += repeat ? bp : count * bp;
        }
        bool topDown = (desc & 0x20) != 0;
        using (var bmp = new Bitmap(w, h, PixelFormat.Format32bppRgb)) {
            var bd = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.WriteOnly, PixelFormat.Format32bppRgb);
            for (int y = 0; y < h; y++) {
                int row = topDown ? y : h - 1 - y;
                Marshal.Copy(px, row * w * 4, new IntPtr(bd.Scan0.ToInt64() + (long)y * bd.Stride), w * 4);
            }
            bmp.UnlockBits(bd);
            var codec = Array.Find(ImageCodecInfo.GetImageEncoders(), c => c.MimeType == "image/jpeg");
            var ep = new EncoderParameters(1);
            ep.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, quality);
            bmp.Save(dst, codec, ep);
        }
    }
}
}
'@

function Clean($s) { ($s -replace '[\\/:*?"<>|]', '').Trim() }

# "Alt+F10" -> virtual-key codes. Modifiers, F1-F24, letters and digits.
function Parse-Hotkey($text) {
    foreach ($part in $text -split '\+' | % { $_.Trim().ToUpper() }) {
        switch -regex ($part) {
            '^(ALT)$'          { 0x12; break }
            '^(CTRL|CONTROL)$' { 0x11; break }
            '^SHIFT$'          { 0x10; break }
            '^WIN$'            { 0x5B; break }
            '^F([1-9]|1\d|2[0-4])$' { 0x6F + [int]$Matches[1]; break }
            '^[A-Z0-9]$'       { [int][char]$part; break }
            default            { throw "Unknown key '$part' in SaveHotkey" }
        }
    }
}

# The keys that save an Instant Replay: the setting, else NVIDIA's own "DVRSave" shortcut (default Alt+F10), or AMD's
# default Ctrl+Shift+S. OBS is asked over its WebSocket instead, so it needs no keys.
function Get-SaveKeys($rec) {
    if ($cfg.SaveHotkey -eq 'none' -or $rec -eq 'obs' -or $rec -eq 'none') { return @() }
    if ($cfg.SaveHotkey) { return @(Parse-Hotkey $cfg.SaveHotkey) }
    if ($rec -eq 'amd') { return @(0x11, 0x10, 0x53) }
    try { $k = @((Get-Content $nvSettings -Raw | ConvertFrom-Json).settings.shortcuts.DVRSave); if ($k.Count) { return [int[]]$k } } catch { }
    @(0x12, 0x79)
}

# Virtual-key codes -> "Alt+F10".
function Format-Hotkey($vks) {
    if (-not $vks) { return 'none' }
    (@($vks) | % {
        switch ($_) { 0x12 { 'Alt' } 0x11 { 'Ctrl' } 0x10 { 'Shift' } 0x5B { 'Win' }
                      default { if ($_ -ge 0x70 -and $_ -le 0x87) { 'F' + ($_ - 0x6F) } else { [string][char]$_ } } }
    }) -join '+'
}

# A minimal WebSocket text client, for OBS's built-in WebSocket server (obs-websocket 5, OBS 28 and later).
Add-Type -TypeDefinition @'
using System; using System.IO; using System.Net.WebSockets; using System.Text; using System.Threading;
namespace DingCam {
public class WsText : IDisposable {
    ClientWebSocket ws = new ClientWebSocket();
    public void Connect(string uri, int ms) {
        if (!ws.ConnectAsync(new Uri(uri), CancellationToken.None).Wait(ms)) throw new TimeoutException("OBS did not answer");
    }
    public void Send(string s) {
        var b = Encoding.UTF8.GetBytes(s);
        ws.SendAsync(new ArraySegment<byte>(b), WebSocketMessageType.Text, true, CancellationToken.None).Wait(5000);
    }
    public string Receive(int ms) {
        var buf = new byte[16384]; var all = new MemoryStream();
        using (var cts = new CancellationTokenSource(ms)) {
            WebSocketReceiveResult r;
            do {
                r = ws.ReceiveAsync(new ArraySegment<byte>(buf), cts.Token).Result;
                if (r.MessageType == WebSocketMessageType.Close) throw new IOException("OBS closed the connection (wrong WebSocket password?)");
                all.Write(buf, 0, r.Count);
            } while (!r.EndOfMessage);
        }
        return Encoding.UTF8.GetString(all.ToArray());
    }
    public void Dispose() {
        try { ws.CloseAsync(WebSocketCloseStatus.NormalClosure, "", CancellationToken.None).Wait(1000); } catch { }
        ws.Dispose();
    }
}
}
'@

# One short OBS session: connect, log in, send the requests in order, return their responses by request name.
# OBS's login: base64(sha256(base64(sha256(password + salt)) + challenge)). Throws if OBS can't be reached.
function Invoke-Obs([string[]]$requests) {
    $oc = Get-ObsConfig
    $ws = New-Object DingCam.WsText
    try {
        $ws.Connect("ws://127.0.0.1:$($oc.Port)", 3000)
        $hello = $ws.Receive(3000) | ConvertFrom-Json
        $identify = @{ rpcVersion = 1; eventSubscriptions = 0 }
        if ($hello.d.authentication) {
            $sha = [Security.Cryptography.SHA256]::Create()
            $hash = { param($s) [Convert]::ToBase64String($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($s))) }
            $identify.authentication = & $hash ((& $hash ($oc.Password + $hello.d.authentication.salt)) + $hello.d.authentication.challenge)
        }
        $ws.Send((@{ op = 1; d = $identify } | ConvertTo-Json -Compress))
        if (($ws.Receive(3000) | ConvertFrom-Json).op -ne 2) { throw 'OBS refused the login (check the WebSocket password).' }
        $out = @{}
        foreach ($r in $requests) {
            $ws.Send((@{ op = 6; d = @{ requestType = $r; requestId = $r } } | ConvertTo-Json -Compress))
            do { $resp = $ws.Receive(5000) | ConvertFrom-Json } while ($resp.op -ne 7 -or $resp.d.requestId -ne $r)
            $out[$r] = $resp.d
        }
        $out
    } finally { $ws.Dispose() }
}

function Test-ObsReplay { try { [bool](Invoke-Obs 'GetReplayBufferStatus').GetReplayBufferStatus.responseData.outputActive } catch { $false } }

if ($Check) {
    $rec = Get-Recorder; $replayOn = $null; $replaySec = 0; $obsError = $null
    if ($rec -eq 'nvidia') {
        try { $v = (Get-Content $nvSettings -Raw | ConvertFrom-Json).settings.video; $replayOn = [bool]$v.irEnabled; $replaySec = [int]$v.irBufferLength } catch { }
    }
    if ($rec -eq 'obs') {
        try { $replayOn = [bool](Invoke-Obs 'GetReplayBufferStatus').GetReplayBufferStatus.responseData.outputActive } catch { $obsError = $_.Exception.InnerException.Message; if (-not $obsError) { $obsError = $_.Exception.Message } }
    }
    $addonIn = if ($wow) { @(Get-ChildItem "$wow\_*_\Interface\AddOns\DingCam\DingCam.toc" -ErrorAction SilentlyContinue | % { $_.Directory.Parent.Parent.Parent.Name }) } else { @() }
    [pscustomobject]@{
        Version = $Version; Settings = $Settings; Log = $log
        WowFolder = $wow; JourneyFolder = $journey
        Recorder = $rec; RecorderName = Get-RecName $rec; RecorderFromSettings = [bool]$cfg.Recorder; Gpu = $gpu
        ClipFolder = if ($rec -eq 'obs') { 'reported by OBS' } else { Get-ClipFolder $rec }
        SaveHotkey = if ($rec -eq 'obs') { 'none needed' } else { Format-Hotkey (Get-SaveKeys $rec) }
        ReplayOn = $replayOn; ReplaySeconds = $replaySec
        ObsInstalled = (Test-Path "$env:APPDATA\obs-studio"); ObsRunning = [bool](Get-Process obs64 -ErrorAction SilentlyContinue)
        ObsWebSocket = (Get-ObsConfig).Enabled; ObsError = $obsError
        AddonIn = $addonIn
    } | ConvertTo-Json -Compress
    exit
}

# Pressed keys mix with whatever the player is holding: Alt+F10 (save a clip) pressed while Shift is held for a
# Shift-bound ability arrives as Alt+Shift+F10, NVIDIA's Instant Replay ON/OFF shortcut, and replay goes off.
# So: wait (up to 3 s) until no other modifier is held. If one still is, lift it just for the shortcut. It isn't
# pressed again afterwards (a re-press could leave it stuck down if the player let go meanwhile); the player's next
# press of that key works as normal.
$script:modKeys = @{ Shift = @(0x10, 0xA0, 0xA1); Ctrl = @(0x11, 0xA2, 0xA3); Alt = @(0x12, 0xA4, 0xA5); Win = @(0x5B, 0x5C) }
function Get-HeldModifiers($vks) {
    $held = @()
    foreach ($g in $script:modKeys.Values) {
        if ($vks | ? { $g -contains $_ }) { continue }   # this modifier is part of the shortcut itself
        $held += @($g | ? { [DingCam.Keys]::GetAsyncKeyState($_) -band 0x8000 })
    }
    , $held
}
function Send-Key($vk, [bool]$up) { [DingCam.Keys]::keybd_event([byte]$vk, [byte][DingCam.Keys]::MapVirtualKey($vk, 0), $(if ($up) { 2 } else { 0 }), [UIntPtr]::Zero) }
function Send-Keys($vks) {
    $until = (Get-Date).AddSeconds(3)
    $held = Get-HeldModifiers $vks
    while ($held.Count -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 50; $held = Get-HeldModifiers $vks }
    if ($held.Count) {
        Log "A key was still held 3 s later ($(($held | % { '0x{0:X2}' -f $_ }) -join ', ')): lifted it so the shortcut stays $(Format-Hotkey $vks)."
        foreach ($vk in $held) { Send-Key $vk $true }
        Start-Sleep -Milliseconds 40
    }
    foreach ($vk in $vks) { Send-Key $vk $false; Start-Sleep -Milliseconds 40 }
    Start-Sleep -Milliseconds 40
    for ($i = $vks.Count - 1; $i -ge 0; $i--) { Send-Key $vks[$i] $true; Start-Sleep -Milliseconds 40 }
}

# How many seconds the recorder keeps (its Instant Replay / Replay Buffer length), or 0 when it can't be read:
# NVIDIA from its overlay settings, OBS from the active profile's basic.ini, AMD not at all.
function Get-ReplaySeconds($rec) {
    if ($rec -eq 'nvidia') {
        try { return [int](Get-Content $nvSettings -Raw | ConvertFrom-Json).settings.video.irBufferLength } catch { return 0 }
    }
    if ($rec -eq 'obs') {
        try {
            $obs = Join-Path $env:APPDATA 'obs-studio'
            $profileDir = $null
            foreach ($ini in 'user.ini', 'global.ini') {   # OBS 30+ keeps the current profile in user.ini, older ones in global.ini
                $p = Join-Path $obs $ini
                if (-not $profileDir -and (Test-Path $p)) {
                    $m = Select-String -Path $p -Pattern '^\s*ProfileDir\s*=\s*(.+)$' | Select-Object -First 1
                    if ($m) { $profileDir = $m.Matches[0].Groups[1].Value.Trim() }
                }
            }
            if (-not $profileDir) { return 0 }
            $basic = Join-Path $obs "basic\profiles\$profileDir\basic.ini"
            if (-not (Test-Path $basic)) { return 0 }
            $section = ''; $mode = 'Simple'; $simple = 20; $adv = 20   # 20 s is OBS's default
            foreach ($line in Get-Content $basic) {
                if ($line -match '^\s*\[(.+)\]\s*$') { $section = $Matches[1]; continue }
                if ($section -eq 'Output' -and $line -match '^\s*Mode\s*=\s*(\S+)') { $mode = $Matches[1] }
                if ($section -eq 'SimpleOutput' -and $line -match '^\s*RecRBTime\s*=\s*(\d+)') { $simple = [int]$Matches[1] }
                if ($section -eq 'AdvOut' -and $line -match '^\s*RecRBTime\s*=\s*(\d+)') { $adv = [int]$Matches[1] }
            }
            return $(if ($mode -eq 'Advanced') { $adv } else { $simple })
        } catch { return 0 }
    }
    0
}

# Seconds to wait after the ding before saving. Normal dings: 5. Level 60: up to 25 for the celebration, but never so
# long that the ding falls out of the clip: at most the replay length minus 6 s. If the length is unknown (AMD), assume
# the shortest any recorder allows (15 s), so the ding is always in.
function Get-SaveWait($rec) {
    if (-not $script:bigMoment) { return 5 }
    $len = Get-ReplaySeconds $rec
    if ($len -le 0) { $len = 15 }
    [Math]::Max(5, [Math]::Min(25, $len - 6))
}

$script:bigMoment = $false   # armed when the newest ding on record is level 59: the 60 ding gets extra time after it
function Save-Clip($dingTime) {
    $wait = Get-SaveWait (Get-Recorder)   # so the moment (and, at 60, as much celebration as fits) lands inside the clip
    if ($wait -ne 5) { Log "Level 60: saving the clip $wait s after the ding (replay length $(Get-ReplaySeconds (Get-Recorder)) s; 0 = unknown)." }
    Start-Sleep -Seconds $wait
    $t0 = Get-Date
    $rec = Get-Recorder
    $clip = $null
    if ($rec -eq 'obs') {   # ask OBS to save its Replay Buffer; it reports the file it wrote
        try {
            $s = Invoke-Obs 'GetReplayBufferStatus', 'GetLastReplayBufferReplay'
            if ($s.GetReplayBufferStatus.responseData.outputActive) {
                $before = $s.GetLastReplayBufferReplay.responseData.savedReplayPath
                $saved = Invoke-Obs 'SaveReplayBuffer'
                if (-not $saved.SaveReplayBuffer.requestStatus.result) { throw "OBS said: $($saved.SaveReplayBuffer.requestStatus.comment)" }
                Log "Signal seen: asked OBS to save its Replay Buffer after $wait s."
                for ($i = 0; $i -lt 30 -and -not $clip; $i++) {
                    Start-Sleep -Seconds 1
                    $p = (Invoke-Obs 'GetLastReplayBufferReplay').GetLastReplayBufferReplay.responseData.savedReplayPath
                    if ($p -and $p -ne $before -and (Test-Path $p)) {
                        try { $f = [IO.File]::Open($p, 'Open', 'Read', 'None'); $f.Close(); $clip = Get-Item $p } catch { }   # still being written
                    }
                }
            } elseif ($cfg.Recorder) { Log 'Signal seen, but the OBS Replay Buffer is off.' }
            else { $rec = Get-GpuRecorder; Log "OBS is open but its Replay Buffer is off: using $(Get-RecName $rec) instead." }
        } catch {
            Log "Could not reach OBS: $($_.Exception.Message)"
            if (-not $cfg.Recorder) { $rec = Get-GpuRecorder }
        }
    }
    if ($rec -ne 'obs' -and -not $clip) {   # NVIDIA / AMD: press the save hotkey, then watch the clip folder
        $keys = @(Get-SaveKeys $rec)
        if ($rec -eq 'nvidia') { Read-ReplayState; $irBefore = $script:irActual }   # replay state just before our press
        if ($keys.Count) { Send-Keys $keys; Log "Signal seen: pressed $(Format-Hotkey $keys) ($(Get-RecName $rec)) after $wait s." }
        if ($rec -eq 'nvidia' -and $keys.Count -and $irBefore -ne $false) { Undo-ReplayOff $keys }
        elseif ($rec -eq 'none') { Log 'Signal seen, but no recorder was found (NVIDIA, AMD or OBS).' }
        else { Log "Signal seen: SaveHotkey is ""none"", so no key was pressed (waiting for a clip anyway)." }
        $dir = Get-ClipFolder $rec
        $deadline = $t0.AddSeconds(45)
        while ($rec -ne 'none' -and -not $clip -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 2
            $c = Get-ChildItem $dir -Recurse -File -Include *.mp4, *.mkv, *.mov -ErrorAction SilentlyContinue |
                 ? { $_.CreationTime -gt $t0.AddSeconds(-3) } | Sort CreationTime | Select -Last 1
            if (-not $c) { continue }
            try { $f = [IO.File]::Open($c.FullName, 'Open', 'Read', 'None'); $f.Close(); $clip = $c } catch { }   # still being written
        }
    }
    if ($clip) {
        $newDir = Join-Path $clipRoot $pendingName
        New-Item -ItemType Directory -Force $newDir | Out-Null
        $dest = Join-Path $newDir ("Ding {0:yyyy-MM-dd HH-mm-ss}{1}" -f $dingTime, $clip.Extension)
        try { New-Item -ItemType HardLink -Path $dest -Target $clip.FullName -ErrorAction Stop | Out-Null }
        catch { Copy-Item $clip.FullName $dest }
        Log "Clip saved: $($clip.FullName) -> $dest"
        if ($script:lastFail) { $script:lastFail = $null; Update-Status }
        return
    }
    $fix = Get-FixText $rec
    Log "No clip was saved ($(Get-RecName $rec)). $fix"
    $script:lastFail = '{0:MMM d, h:mm tt}' -f $dingTime
    $wasOff = $false
    if ($rec -eq 'nvidia') {   # NVIDIA may have switched Instant Replay off by itself: turn it back on for the next moment
        Read-ReplayState; $wasOff = ($script:irActual -eq $false)
        $script:irLastTry = [datetime]::MinValue; Ensure-Replay
    }
    Update-Status
    if ($wasOff -and $script:irActual) {
        Notify 'DingCam: clip NOT saved' 'NVIDIA Instant Replay had switched itself off. DingCam turned it back on, so the next clip will save.'
    } else {
        Notify 'DingCam: clip NOT saved' "$(Get-RecName $rec) looks off. $fix"
    }
}

function Notify($title, $text) {
    try {
        [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $xml = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent([Windows.UI.Notifications.ToastTemplateType]::ToastText02)
        $t = $xml.GetElementsByTagName('text'); [void]$t.Item(0).AppendChild($xml.CreateTextNode($title)); [void]$t.Item(1).AppendChild($xml.CreateTextNode($text))
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show([Windows.UI.Notifications.ToastNotification]::new($xml))
    } catch { Log "Notification failed: $($_.Exception.Message)" }
}

function Save-Instant($path, $dingTime) {
    # Move the .tga out of the game's Screenshots folder into Instant\_New, as .jpg (falls back to moving the .tga).
    $newDir = Join-Path $instantRoot $pendingName
    New-Item -ItemType Directory -Force $newDir | Out-Null
    $base = Join-Path $newDir ("Ding {0:yyyy-MM-dd HH-mm-ss}" -f $dingTime)
    for ($i = 0; $i -lt 20; $i++) {   # wait until WoW has finished writing it
        try { $s = [IO.File]::Open($path, 'Open', 'Read', 'None'); $s.Close(); break } catch { Start-Sleep -Milliseconds 250 }
    }
    try { [DingCam.Tga]::ToJpeg($path, "$base.jpg", 92) } catch { Log "Conversion failed: $($_.Exception.Message)" }
    if ((Test-Path "$base.jpg") -and (Get-Item "$base.jpg").Length -gt 10KB) {
        Remove-Item $path -Force
        Log "Instant shot saved: $path -> $base.jpg"
    } else {
        Move-Item $path "$base.tga" -Force
        Log "Instant shot moved as .tga (conversion failed): $path -> $base.tga"
    }
}

function Save-Banner($path, $dingTime) {
    $newDir = Join-Path $bannerRoot $pendingName
    New-Item -ItemType Directory -Force $newDir | Out-Null
    $dest = Join-Path $newDir ("Ding {0:yyyy-MM-dd HH-mm-ss}{1}" -f $dingTime, [IO.Path]::GetExtension($path))
    Start-Sleep -Milliseconds 500   # let WoW finish writing it
    Copy-Item $path $dest
    $script:bannerSources[$path] = 1
    $script:bannerOf[$dest] = $path
    Log "Banner saved: $path -> $dest"
}
$script:bannerSources = @{}   # screenshots already used as banners (so loot/zone filing doesn't claim them)
$script:bannerOf = @{}        # pending banner copy -> its source screenshot

# Tells the addon (read at login or /reload): which recorder, whether it's on and its length (when known: NVIDIA
# and OBS report both, AMD neither), last failed clip, level 60 mode armed, and when the helper last
# checked in (so the addon can tell you if the helper isn't running).
$script:lastFail = $null
function Update-Status {
    $rec = Get-Recorder; $on = $null; $len = 0
    if ($rec -eq 'obs') {
        $on = Test-ObsReplay
        if (-not $on -and -not $cfg.Recorder) { $rec = Get-GpuRecorder; $on = $null }   # auto: clips fall back to the graphics card
    }
    if ($rec -eq 'nvidia') {
        try { $v = (Get-Content $nvSettings -Raw | ConvertFrom-Json).settings.video; $on = [bool]$v.irEnabled; $len = [int]$v.irBufferLength } catch { }
        if ($script:irActual -eq $false -and $script:irTries -ge 3) { $on = $false }   # NVIDIA's setting says on, but it's off and DingCam couldn't fix it
    }
    if ($rec -eq 'obs') { $len = Get-ReplaySeconds 'obs' }
    $seen = [Math]::Floor([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() / 60) * 60   # to the minute, so the file changes at most once a minute
    $lua = "-- Written by the DingCam helper on your PC. Do not edit.`r`nDingCamStatus = {{ replayOff = {0}, lastFail = {1}, bigMoment = {2}, bigMomentChar = `"{4}`", replayLength = {3}, helperVersion = `"{5}`", helperSeen = {6}, recorder = `"{7}`" }}`r`n" -f `
           ($(if ($on -eq $false) { 'true' } else { 'false' })), ($(if ($script:lastFail) { '"' + $script:lastFail + '"' } else { 'nil' })),
           ($(if ($script:bigMoment) { 'true' } else { 'false' })), $len, ($script:bigMomentChar -replace '["\\]', ''), $Version, $seen, $rec
    foreach ($d in Get-ChildItem "$wow\_*_\Interface\AddOns\DingCam" -Directory -ErrorAction SilentlyContinue) {
        $p = Join-Path $d.FullName 'Status.lua'
        if (-not (Test-Path $p) -or (Get-Content $p -Raw) -ne $lua) { [IO.File]::WriteAllText($p, $lua) }
    }
    if ($on -eq $false -and $script:replayWasOn -and (Get-Process Wow* -ErrorAction SilentlyContinue)) {
        Notify "DingCam: $(Get-RecName $rec) is OFF" "Clips will not be saved. $(Get-FixText $rec)"
    }
    $script:replayWasOn = ($on -ne $false)
}
$script:replayWasOn = $true

# NVIDIA can forget Instant Replay when its background service restarts (a driver or NVIDIA app update): it comes back
# OFF while its saved setting (ShareSettings.json irEnabled) still says on, so clips silently fail. The NVIDIA overlay's
# own log shows the real state ("IR Enabled" / "IR Disabled", and its status at startup). When the setting says on but
# the log says off, DingCam presses NVIDIA's Instant Replay shortcut once (Alt+Shift+F10 unless you changed it) and checks
# the log confirms it. If you turned Instant Replay off yourself, the setting says off too, and DingCam leaves it alone.
$nvLog = "$env:LOCALAPPDATA\NVIDIA Corporation\NVIDIA Overlay\console.log"
$script:nvLogPos = 0; $script:irTail = ''; $script:irActual = $null   # $true on, $false off, $null unknown
$script:irLastTry = [datetime]::MinValue; $script:irTries = 0
function Read-ReplayState {
    if (-not (Test-Path $nvLog)) { $script:irActual = $null; return }
    $text = $null
    try {
        $fs = [IO.File]::Open($nvLog, 'Open', 'Read', 'ReadWrite, Delete')
        try {
            if ($fs.Length -lt $script:nvLogPos) { $script:nvLogPos = 0; $script:irTail = ''; $script:irActual = $null; $script:irTries = 0 }   # new log: NVIDIA restarted
            if ($fs.Length -gt $script:nvLogPos) {
                [void]$fs.Seek($script:nvLogPos, 'Begin')
                $text = $script:irTail + (New-Object IO.StreamReader($fs)).ReadToEnd()
                $script:nvLogPos = $fs.Length
            }
        } finally { $fs.Close() }
    } catch { return }
    if (-not $text) { return }
    $ms = [regex]::Matches($text, 'ShadowPlayService\s+IR (Enabled|Started|Disabled)\b|GetInstantReplayEnableStatus returns:\s*\{\s*"status":\s*(true|false)|instant replay was disabled')
    if ($ms.Count) { $script:irActual = -not ($ms[$ms.Count - 1].Value -match 'Disabled|false|was disabled') }   # the newest one wins
    $script:irTail = if ($text.Length -gt 400) { $text.Substring($text.Length - 400) } else { $text }   # a status block cut in half
}
# NVIDIA's Instant Replay on/off shortcut: its own setting (DVRToggle), else Alt+Shift+F10.
function Get-ToggleKeys {
    $keys = @(0x12, 0x10, 0x79)
    try {
        $j = Get-Content $nvSettings -Raw -ErrorAction Stop | ConvertFrom-Json
        if (@($j.settings.shortcuts.DVRToggle).Count -ge 2) { $keys = @($j.settings.shortcuts.DVRToggle | % { [int]$_ }) }
    } catch { }
    , $keys
}
# Replay was on, DingCam pressed the save shortcut, and NVIDIA's log now says replay went OFF: the press itself switched
# it off (it arrived as the on/off shortcut). That also flips NVIDIA's saved setting to off, so Ensure-Replay would take
# it for the player's choice and leave it. Switch it straight back on, so the next moment still gets a clip.
function Undo-ReplayOff($saveKeys) {
    Start-Sleep -Milliseconds 1500
    Read-ReplayState
    if ($script:irActual -ne $false) { return }
    $toggle = Get-ToggleKeys
    Log "Instant Replay went OFF right after DingCam pressed $(Format-Hotkey $saveKeys). Turning it back on with $(Format-Hotkey $toggle)."
    Send-Keys $toggle
    Start-Sleep -Seconds 3
    Read-ReplayState
    if ($script:irActual) {
        Log 'Instant Replay is back on.'
        Notify 'DingCam: Instant Replay switched back on' 'Replay was switched off by mistake while saving a clip. DingCam turned it back on, so the next clips will save. This clip may be missing.'
    } else {
        Log "Could not confirm Instant Replay is back on."
        Notify 'DingCam: NVIDIA Instant Replay is OFF' 'Clips will not be saved. Press Alt+Z and turn Instant Replay on.'
    }
}
function Ensure-Replay {
    if ($cfg.Recorder -and ([string]$cfg.Recorder).ToLower() -ne 'nvidia') { return }   # you chose another recorder
    Read-ReplayState
    if ($script:irActual -ne $false) { return }   # on, or unknown (no NVIDIA app log): do nothing
    $pref = $null; $keys = @(0x12, 0x10, 0x79)   # Alt+Shift+F10, NVIDIA's default Instant Replay shortcut
    try {
        $j = Get-Content $nvSettings -Raw | ConvertFrom-Json; $pref = $j.settings.video.irEnabled
        if (@($j.settings.shortcuts.DVRToggle).Count -ge 2) { $keys = @($j.settings.shortcuts.DVRToggle | % { [int]$_ }) }
    } catch { }
    if ($pref -ne $true) { return }   # you switched it off yourself
    $ov = Get-Process 'NVIDIA Overlay' -ErrorAction SilentlyContinue | Sort StartTime | Select -First 1
    if (-not $ov -or ((Get-Date) - $ov.StartTime).TotalSeconds -lt 20) { return }   # NVIDIA is still starting up
    if ($script:irTries -ge 3 -or ((Get-Date) - $script:irLastTry).TotalMinutes -lt 5) { return }
    $script:irLastTry = Get-Date; $script:irTries++
    Send-Keys $keys
    Start-Sleep -Seconds 3
    Read-ReplayState
    if ($script:irActual) {
        $script:irTries = 0
        Log "NVIDIA Instant Replay was off although NVIDIA's setting says on (NVIDIA restarted?). Turned it back on with $(Format-Hotkey $keys)."
    } else {
        Log "Tried to turn NVIDIA Instant Replay back on (try $($script:irTries) of 3), but NVIDIA's log doesn't confirm it."
        if ($script:irTries -ge 3) { Notify 'DingCam: NVIDIA Instant Replay is OFF' 'DingCam could not turn it back on. Press Alt+Z and turn Instant Replay on.' }
    }
}

# Reads one table (DingCamDB, DingCamEvents, DingCamLoot, DingCamZones; DingCamExtras from DingCamExtras.lua)
# from the addons' SavedVariables.
function Get-SvEntries($varName, $file = 'DingCam.lua') {
    foreach ($sv in Get-ChildItem "$wow\_*_\WTF\Account\*\SavedVariables\$file" -ErrorAction SilentlyContinue) {
        $raw = Get-Content $sv.FullName -Raw
        $block = [regex]::Match($raw, "(?ms)^$varName = \{(.*?)^\}\s*$")   # the table's own closing brace sits alone on its line
        if (-not $block.Success) { continue }
        foreach ($m in [regex]::Matches($block.Groups[1].Value, '\{([^{}]*)\}')) {
            $b = $m.Groups[1].Value
            $g = { param($k) if ($b -match "\[`"$k`"\]\s*=\s*(?:`"((?:[^`"\\]|\\.)*)`"|([^,\r\n]*))") { if ($Matches[1]) { $Matches[1] -replace '\\(.)', '$1' } else { $Matches[2].Trim() } } }
            if (& $g 'time') {
                [pscustomobject]@{ Level = & $g 'level'; Item = & $g 'item'; Name = & $g 'name'; Kind = & $g 'kind'; With = & $g 'with'
                                   Char = & $g 'char'; Zone = & $g 'zone'; Played = & $g 'played'; Test = [bool](& $g 'test')
                                   NoClip = [bool](& $g 'noclip'); NoShot = [bool](& $g 'noshot'); NoBanner = [bool](& $g 'nobanner')
                                   When = [DateTimeOffset]::FromUnixTimeSeconds([long](& $g 'time')).LocalDateTime }
            }
        }
    }
}

# Folder names: the addon (1.3.6+) files every character under its full name ("Confessor Faithforge"). Older addons used
# the first name only. The addon's DingCamNames says which full name each old first name belongs to: the old folders
# are moved to the full name, and old saved moments resolve to it (so nothing is filed or copied twice).
# The same first name claimed on two WoW accounts can't be told apart, so that one is left alone.
function Get-NameMap {
    $map = @{}; $clash = @{}
    foreach ($sv in Get-ChildItem "$wow\_*_\WTF\Account\*\SavedVariables\DingCam.lua" -ErrorAction SilentlyContinue) {
        $block = [regex]::Match((Get-Content $sv.FullName -Raw -Encoding UTF8), '(?ms)^DingCamNames = \{(.*?)^\}\s*$')
        if (-not $block.Success) { continue }
        foreach ($m in [regex]::Matches($block.Groups[1].Value, '\["((?:[^"\\]|\\.)*)"\]\s*=\s*"((?:[^"\\]|\\.)*)"')) {
            $first = $m.Groups[1].Value -replace '\\(.)', '$1'; $full = $m.Groups[2].Value -replace '\\(.)', '$1'
            if ($map.ContainsKey($first) -and $map[$first] -ne $full) { $clash[$first] = 1 } else { $map[$first] = $full }
        }
    }
    foreach ($k in @($clash.Keys)) { $map.Remove($k) }
    $map
}
$script:nameMap = @{}
function Resolve-Char($c) { if ($c -and $script:nameMap.ContainsKey($c)) { $script:nameMap[$c] } else { $c } }

function Move-OldFolders {
    $script:nameMap = Get-NameMap
    foreach ($first in @($script:nameMap.Keys)) {
        $full = $script:nameMap[$first]
        if ((Clean $first) -eq (Clean $full)) { continue }
        foreach ($root in $clipRoot, $bannerRoot, $instantRoot, $lootRoot, $bossRoot, $rareRoot, $zoneRoot, $gearRoot, $momentRoot, $flightRoot, $profRoot, $questRoot) {
            $old = Join-Path $root (Clean $first); $new = Join-Path $root (Clean $full)
            if (-not (Test-Path -LiteralPath $old -PathType Container)) { continue }
            if (-not (Test-Path -LiteralPath $new)) {
                Move-Item -LiteralPath $old $new
                Log "Folder moved to the full character name: $old -> $new"
                continue
            }
            $kept = 0
            foreach ($f in Get-ChildItem -LiteralPath $old -File) {
                $dest = Join-Path $new $f.Name
                if (Test-Path -LiteralPath $dest) { $kept++ } else { Move-Item -LiteralPath $f.FullName $dest }
            }
            if (-not (Get-ChildItem -LiteralPath $old -Force)) { Remove-Item -LiteralPath $old; Log "Folder merged into the full character name: $old -> $new" }
            else { Log "Folder merged into $new, except $kept file(s) whose names already exist there: $old" }
        }
    }
}

function Format-Played($sec) {
    if (-not $sec) { return $null }
    $t = [TimeSpan]::FromSeconds([double]$sec)
    if ($t.TotalDays -ge 1) { '{0}d {1}h played' -f [int][Math]::Floor($t.TotalDays), $t.Hours } else { '{0}h {1}m played' -f $t.Hours, $t.Minutes }
}

# Level 60 "big moment": armed while the character last saved as playing (DingCamActive, written by the addon at
# login and on each ding, saved on reload/logout) is level 59. Alts don't disarm it unless you're playing them.
$script:bigMomentChar = ''
function Update-BigMoment {
    $armed = $false; $char = ''
    # Oldest first, so the most recently saved game folder has the final say.
    foreach ($sv in Get-ChildItem "$wow\_*_\WTF\Account\*\SavedVariables\DingCam.lua" -ErrorAction SilentlyContinue | Sort LastWriteTime) {
        $m = [regex]::Match((Get-Content $sv.FullName -Raw), '(?ms)^DingCamActive = \{(.*?)^\}\s*$')
        if (-not $m.Success) { continue }
        $b = $m.Groups[1].Value
        if ($b -match '\["level"\]\s*=\s*(\d+)') { $armed = ([int]$Matches[1] -eq 59) }
        if ($b -match '\["nobig"\]\s*=\s*true') { $armed = $false }   # the longer level 60 clip is switched off in the addon
        if ($b -match '\["char"\]\s*=\s*"([^"]*)"') { $char = $Matches[1] }
    }
    if (-not $armed) { $char = '' }
    if ($armed -ne $script:bigMoment -or $char -ne $script:bigMomentChar) {
        $script:bigMoment = $armed; $script:bigMomentChar = $char
        Log "Level 60 big moment $(if ($armed) { "ARMED for $char" } else { 'off' })."; Update-Status
    }
}

# Files pending clips / instant shots / banners. Each belongs to the closest ding or kill on record.
function File-Pending {
    $entries = $null
    foreach ($root in $clipRoot, $bannerRoot, $instantRoot) {
        $files = Get-ChildItem (Join-Path $root $pendingName) -Filter 'Ding *' -File -ErrorAction SilentlyContinue
        if (-not $files) { continue }
        if ($null -eq $entries) {
            $entries = @(@(Get-SvEntries 'DingCamDB' | % { $_.Kind = 'ding'; $_ }) + @(Get-SvEntries 'DingCamEvents') +
                         @(Get-SvEntries 'DingCamExtras' 'DingCamExtras.lua'))
        }
        foreach ($f in $files) {
            $t = [datetime]::ParseExact($f.BaseName.Substring(5), 'yyyy-MM-dd HH-mm-ss', $null)
            # Moments whose clip was switched off took no .tga, so they never own a pending file (File-Copies files
            # their normal screenshots instead).
            $near = @($entries | ? { -not $_.NoClip -and [Math]::Abs(($t - $_.When).TotalSeconds) -le 30 } |
                      Sort { [Math]::Abs(($t - $_.When).TotalSeconds) })   # closest first (two quick levels)
            if (-not $near) { continue }
            # One clip can belong to several moments at once (a boss kill that also dings you): the closest moment,
            # plus any other within 3 s of it, each get the file.
            $owners = @($near | ? { [Math]::Abs(($_.When - $near[0].When).TotalSeconds) -le 3 })
            if ($root -eq $bannerRoot) { $owners = @($owners | ? { $_.Kind -eq 'ding' -and -not $_.NoBanner }) }   # only dings have a banner
            if ($root -eq $instantRoot) {
                $owners = @($owners | ? { -not $_.NoShot })
                if (-not $owners) {   # the .tga only started the clip: this moment's screenshot is switched off
                    Remove-Item $f.FullName -Force; Log "Instant shot removed (screenshot switched off in the addon): $($f.Name)"; continue
                }
            }
            if (-not $owners) {   # a "banner" next to a kill was really some other screenshot (loot, zone)
                $src = $script:bannerOf[$f.FullName]
                if ($src) { $script:bannerSources.Remove($src) }   # hand the original back to loot/zone filing
                Remove-Item $f.FullName -Force; continue
            }
            $dests = foreach ($e in $owners) {
                $test = if ($e.Test) { 'TEST ' } else { '' }
                $at = '{0:yyyy-MM-dd HH-mm-ss}' -f $e.When
                switch ($e.Kind) {
                    'ding' {
                        $played = Format-Played $e.Played
                        $name = "{0}Level {1:D2} - {2}{3} - {4:yyyy-MM-dd HH-mm}{5}" -f $test, [int]$e.Level, $e.Zone, ($(if ($played) { " - $played" } else { '' })), $e.When, $f.Extension
                        $destRoot = $root }
                    'partyding' {   # partner's ding while grouped: filed under THEIR character
                        $name = "{0}Level {1:D2} - {2} - with {3} - {4:yyyy-MM-dd HH-mm}{5}" -f $test, [int]$e.Level, $e.Zone, $e.With, $e.When, $f.Extension
                        $destRoot = $root }
                    'boss'       { $destRoot = $bossRoot;   $name = "$test$($e.Name) - $($e.Zone) - $at$($f.Extension)" }
                    'rare'       { $destRoot = $rareRoot;   $name = "$test$($e.Name) - $($e.Zone) - $at$($f.Extension)" }
                    'moment'     { $destRoot = $momentRoot; $name = "$test$($e.Zone) - $at$($f.Extension)" }
                    'firstmount' { $destRoot = $momentRoot; $name = "${test}First mount - $($e.Zone) - $at$($f.Extension)" }
                    'clutch'     { $destRoot = $momentRoot; $name = "${test}Clutch survival - $($e.Zone) - $at$($f.Extension)" }
                    'arrival'    { $destRoot = $zoneRoot;   $name = "$test$($e.Name) - arrival - $at$($f.Extension)" }
                    'flightpath' { $destRoot = $flightRoot; $name = "$test$($e.Name) - $at$($f.Extension)" }
                    'profession' { $destRoot = $profRoot;   $name = "$test$($e.Name) - $($e.Zone) - $at$($f.Extension)" }
                    'quest'      { $destRoot = $questRoot;  $name = "$test$($e.Name) - $at$($f.Extension)" }
                    default      { $destRoot = $momentRoot; $name = "$test$($e.Kind) - $($e.Zone) - $at$($f.Extension)" }
                }
                $charDir = Join-Path $destRoot (Clean (Resolve-Char $e.Char))
                New-Item -ItemType Directory -Force $charDir | Out-Null
                Join-Path $charDir (Clean $name)
            }
            $dests = @($dests | ? { -not (Test-Path $_) })
            # An instant shot belongs to ONE moment: the closest one still without its picture (two moments at once
            # each took their own shot). Clips and banners are shared by every moment within 3 s.
            if ($root -eq $instantRoot) { $dests = @($dests | Select -First 1) }
            if (-not $dests) {
                if ($root -eq $instantRoot) { Remove-Item $f.FullName -Force; Log "Extra shot of an already-pictured moment removed: $($f.Name)" }
                continue
            }
            foreach ($extra in $dests | Select -Skip 1) {   # extra owners get a hard link (same file, no extra space), or a copy
                try { New-Item -ItemType HardLink -Path $extra -Target $f.FullName -ErrorAction Stop | Out-Null } catch { Copy-Item $f.FullName $extra }
                Log "Filed (also): $($f.Name) -> $extra"
            }
            Move-Item $f.FullName $dests[0]; Log "Filed: $($f.Name) -> $($dests[0])"
        }
    }
}

# Loot and zone shots stay in Screenshots; copies are filed per character. Each screenshot is used once,
# matched to the entry it was taken for (taken within about a second of the logged time).
# Moments whose clip was switched off in the addon (noclip) took normal screenshots instead of the .tga: their
# picture (dingshot / bossshot / rareshot, unless noshot) and a level-up's banner (about 5 s later, unless nobanner)
# are filed the same way, under the same names a clip's pictures get.
function File-Copies {
    $shots = @(Get-ChildItem "$wow\_*_\Screenshots\*.jpg" -File -ErrorAction SilentlyContinue | ? { -not $script:bannerSources.ContainsKey($_.FullName) })
    if (-not $shots) { return }
    $noClip = @(@(Get-SvEntries 'DingCamDB' | % { $_.Kind = 'ding'; $_ }) + @(Get-SvEntries 'DingCamEvents')) | ? { $_.NoClip }
    $noClipShots = foreach ($m in $noClip) {
        if (-not $m.NoShot) { $c = $m.PSObject.Copy(); $c.Kind = "$($m.Kind)shot"; $c }
        if ($m.Kind -eq 'ding' -and -not $m.NoBanner) { $c = $m.PSObject.Copy(); $c.Kind = 'banner'; $c }
    }
    $todo = @(@(Get-SvEntries 'DingCamLoot' | % { $_.Kind = 'loot'; $_ }) + @(Get-SvEntries 'DingCamZones' | % { $_.Kind = 'zone'; $_ }) +
              @(Get-SvEntries 'DingCamGear' | % { $_.Kind = 'gear'; $_ }) + @($noClipShots)) |
            Sort { $_.When.AddSeconds($(if ($_.Kind -eq 'banner') { 5 } else { 0 })) }
    $used = @{}
    foreach ($e in $todo) {
        $test = if ($e.Test) { 'TEST ' } else { '' }
        $from, $to, $offset = -1, 4, 0.5   # seconds after the logged time the shot may be taken (the time is rounded down)
        if ($e.Kind -eq 'loot') {
            $dir = Join-Path $lootRoot (Clean (Resolve-Char $e.Char))
            $name = "{0}{1} - {2} - {3:yyyy-MM-dd HH-mm-ss}.jpg" -f $test, $e.Item, $e.Zone, $e.When
        } elseif ($e.Kind -eq 'gear') {
            $dir = Join-Path $gearRoot (Clean (Resolve-Char $e.Char))
            $name = "{0}Level {1:D2} - {2:yyyy-MM-dd HH-mm}.jpg" -f $test, [int]$e.Level, $e.When
        } elseif ($e.Kind -eq 'dingshot' -or $e.Kind -eq 'banner') {
            $played = Format-Played $e.Played
            $dir = Join-Path $(if ($e.Kind -eq 'banner') { $bannerRoot } else { $instantRoot }) (Clean (Resolve-Char $e.Char))
            $name = "{0}Level {1:D2} - {2}{3} - {4:yyyy-MM-dd HH-mm}.jpg" -f $test, [int]$e.Level, $e.Zone, ($(if ($played) { " - $played" } else { '' })), $e.When
            if ($e.Kind -eq 'banner') { $from, $to, $offset = 3.5, 8, 5.5 }
        } elseif ($e.Kind -eq 'bossshot' -or $e.Kind -eq 'rareshot') {
            $dir = Join-Path $(if ($e.Kind -eq 'bossshot') { $bossRoot } else { $rareRoot }) (Clean (Resolve-Char $e.Char))
            $name = "{0}{1} - {2} - {3:yyyy-MM-dd HH-mm-ss}.jpg" -f $test, $e.Name, $e.Zone, $e.When
        } else {
            $dir = Join-Path $zoneRoot (Clean (Resolve-Char $e.Char))
            $name = "{0} - Level {1:D2} - {2:yyyy-MM-dd HH-mm}.jpg" -f $e.Zone, [int]$e.Level, $e.When
        }
        $dest = Join-Path $dir (Clean $name)
        $target = $e.When.AddSeconds($offset)
        $shot = $shots | ? { -not $used.ContainsKey($_.FullName) } |
                ? { $d = ($_.CreationTime - $e.When).TotalSeconds; $d -ge $from -and $d -le $to } |
                Sort { [Math]::Abs(($_.CreationTime - $target).TotalSeconds) } | Select -First 1
        if (-not $shot) { continue }
        $used[$shot.FullName] = 1
        if (Test-Path $dest) { continue }
        New-Item -ItemType Directory -Force $dir | Out-Null
        Copy-Item $shot.FullName $dest
        Log "$($e.Kind) shot filed: $($shot.Name) -> $dest"
    }
}

# Session Recap diary (DingCamDiary, built into the addon since 1.3.0) -> Diary\<Character>.txt (one line per session,
# rewritten when it changes).
function Export-Diary {
    foreach ($sv in Get-ChildItem "$wow\_*_\WTF\Account\*\SavedVariables\DingCam.lua" -ErrorAction SilentlyContinue) {
        $block = [regex]::Match((Get-Content $sv.FullName -Raw -Encoding UTF8), '(?ms)^DingCamDiary = \{(.*?)^\}\s*$')
        if (-not $block.Success) { continue }
        # One file per character, under its full name. An old first-name diary that the addon hasn't moved yet goes
        # in front of the full-name one.
        $byChar = [ordered]@{}
        foreach ($c in [regex]::Matches($block.Groups[1].Value, '\["((?:[^"\\]|\\.)*)"\]\s*=\s*\{([^{}]*)\}')) {
            $key = $c.Groups[1].Value -replace '\\(.)', '$1'
            $char = Clean (Resolve-Char $key)
            $lines = @([regex]::Matches($c.Groups[2].Value, '"((?:[^"\\]|\\.)*)"') | % { $_.Groups[1].Value -replace '\\(.)', '$1' })
            if (-not $lines) { continue }
            if (-not $byChar.Contains($char)) { $byChar[$char] = @() }
            if ($key -ne (Resolve-Char $key)) { $byChar[$char] = $lines + $byChar[$char] } else { $byChar[$char] = $byChar[$char] + $lines }
        }
        foreach ($char in $byChar.Keys) {
            New-Item -ItemType Directory -Force $diaryRoot | Out-Null
            $path = Join-Path $diaryRoot "$char.txt"
            $text = ($byChar[$char] -join "`r`n") + "`r`n"
            if (-not (Test-Path -LiteralPath $path) -or [IO.File]::ReadAllText($path) -ne $text) {
                [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding($false)))
                Log "Diary exported: $path ($(@($byChar[$char]).Count) sessions)"
            }
        }
    }
    # The old first-name diary file is replaced by the full-name one.
    foreach ($first in @($script:nameMap.Keys)) {
        $old = Join-Path $diaryRoot ((Clean $first) + '.txt'); $new = Join-Path $diaryRoot ((Clean $script:nameMap[$first]) + '.txt')
        if ($old -ne $new -and (Test-Path -LiteralPath $old) -and (Test-Path -LiteralPath $new)) { Remove-Item -LiteralPath $old; Log "Old diary file replaced by $new" }
    }
}

if ($Once) { Save-Clip (Get-Date); File-Pending; exit }

$startRec = Get-Recorder
Log "DingCam helper $Version started. WoW: $wow | Recorder: $(Get-RecName $startRec)$(if ($startRec -ne 'obs') { " (clips in $(Get-ClipFolder $startRec), save keys $(Format-Hotkey (Get-SaveKeys $startRec)))" }) | Journey: $journey"
Update-BigMoment
Ensure-Replay
Update-Status
$seen = @{}
foreach ($d in Get-ChildItem "$wow\_*_\Screenshots" -Directory -ErrorAction SilentlyContinue) { foreach ($p in [IO.Directory]::GetFiles($d.FullName)) { $seen[$p] = 1 } }
$lastDing = [datetime]::MinValue      # creation time of the last .tga signal
$bannerTaken = $true
$svStamp = $null; $lastSvCheck = Get-Date; $lastSvPoll = Get-Date; $lastNvStamp = $null

while ($true) {
  try {
    Start-Sleep -Milliseconds 500
    $now = Get-Date
    $new = foreach ($d in Get-ChildItem "$wow\_*_\Screenshots" -Directory -ErrorAction SilentlyContinue) {
        foreach ($p in [IO.Directory]::GetFiles($d.FullName)) { if (-not $seen.ContainsKey($p)) { $seen[$p] = 1; Get-Item $p } }
    }
    foreach ($f in $new | Sort CreationTime) {
        if ($f.Extension -eq '.tga') {
            if (($f.CreationTime - $lastDing).TotalSeconds -gt 3) {   # a 2nd event seconds later (double level) still gets its own clip
                $lastDing = $f.CreationTime; $bannerTaken = $false
                try { Save-Instant $f.FullName $lastDing } catch { Log "Instant shot error: $($_.Exception.Message)" }
                Save-Clip $lastDing
            } else {
                # A second signal within 3 s (DingCam and DingCam Extras at the same moment): the clip already being
                # saved covers it, and filing gives that clip to every moment within 3 s. Its shot still gets filed.
                try { Save-Instant $f.FullName $f.CreationTime } catch { Log "Instant shot error: $($_.Exception.Message)" }
            }
        } elseif (-not $bannerTaken) {
            $gap = ($f.CreationTime - $lastDing).TotalSeconds
            # banner is taken 4.5 s after the glow shot; tight window so a loot or zone shot can't be mistaken for it
            if ($gap -ge 4.0 -and $gap -le 5.5) { $bannerTaken = $true; Save-Banner $f.FullName $lastDing }
        }
    }
    $nvStamp = (Get-Item $nvSettings -ErrorAction SilentlyContinue).LastWriteTime   # Instant Replay toggled? update the addon's status right away
    if ($nvStamp -ne $lastNvStamp) {
        if ($lastNvStamp) { $script:lastFail = $null }   # NVIDIA settings changed: clear the old "clip not saved" warning
        $lastNvStamp = $nvStamp; Update-Status
    }
    if (($now - $lastSvCheck).TotalSeconds -ge 30) { $lastSvCheck = $now; Ensure-Replay; Update-Status }
    # SavedVariables written (logout or /reload)? File everything and re-check the level 60 arming within ~2 s.
    if (($now - $lastSvPoll).TotalSeconds -ge 2) {
        $lastSvPoll = $now
        # (-Include silently matches nothing with wildcard folders in the path, so each name is listed on its own)
        $stamp = ('DingCam.lua', 'DingCamExtras.lua' | % { Get-ChildItem "$wow\_*_\WTF\Account\*\SavedVariables\$_" -ErrorAction SilentlyContinue } |
                  Measure LastWriteTime -Maximum).Maximum
        if ($stamp -and $stamp -ne $svStamp) { $svStamp = $stamp; Start-Sleep -Milliseconds 500; Update-BigMoment; Move-OldFolders; File-Pending; File-Copies; Export-Diary }
    }
  } catch { Log "Error (helper keeps running): $($_.Exception.Message)"; Start-Sleep -Seconds 2 }
}
