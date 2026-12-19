# 英語の表示（サーバーと同期の制御）のテスト。tests/Run-Tests.ps1 の最後に読み込まれる。
# Run-Tests.ps1 の Start-TGroup、Test-It、InModule、Assert-*、Reset-TGraph、Get-TCalls、New-TSchema と、$root、$tmp、$snapPath を使う。
# 言語を英語にしたテストは、finally で日本語に戻す（ほかのテストは日本語の文言で確かめる）。

Start-TGroup '英語の表示（サーバーと同期の制御）'

function Invoke-TApiLang([string]$Method, [string]$Name, $Data = $null, $Query = $null, [string]$Language) {
    InModule { param($s, $m, $n, $q, $d, $l) Invoke-CssWebApi -Shared $s -Method $m -Name $n -Query $q -Data $d -Language $l } $script:LangShared, $Method, $Name, $Query, $Data, $Language
}
function Get-TLogText($Body) { @($Body.log | ForEach-Object { $_.Text }) -join "`n" }

Test-It 'API: X-Css-Lang が en なら英語。ないときと ja・en 以外は起動したときの言語' {
    Reset-TGraph (New-TSchema)
    try {
        $script:LangShared = InModule { param($w, $s) New-CssWebShared -WorkspacePath $w -AdSnapshotPath $s } (Join-Path $tmp 'ws-lang-api'), $snapPath
        Assert-Equal 'ja' $script:LangShared.Language '起動したときの言語'
        $r = Invoke-TApiLang GET plan -Query @{ action = 'start' } -Language en
        Assert-Equal '200|Start staging|Start|contoso.example (AD2AADProvisioning.abc.def)' "$($r.Status)|$($r.Body.title)|$($r.Body.confirm)|$($r.Body.target)"
        Assert-True (($r.Body.lines -join ' ') -like '*Pauses the sync job (pause).*') ($r.Body.lines -join ' ')
        Assert-True (($r.Body.lines -join ' ') -notmatch '[\u3040-\u30ff]') '日本語が混ざらない'
        $r = Invoke-TApiLang GET plan -Query @{ action = 'start' }
        Assert-Equal '開始する|contoso.example（AD2AADProvisioning.abc.def）' "$($r.Body.confirm)|$($r.Body.target)" 'ヘッダーがなければ起動したときの言語（前の要求の言語を引き継がない）'
        foreach ($bad in 'fr', 'en"><script>', 'xx-en', ' ') {
            Assert-Equal '開始する' (Invoke-TApiLang GET plan -Query @{ action = 'start' } -Language $bad).Body.confirm "ja と en 以外: '$bad'"
        }
        Assert-Equal 'Start' (Invoke-TApiLang GET plan -Query @{ action = 'start' } -Language 'en-US').Body.confirm 'en-US は en'
        $r = Invoke-TApiLang POST mapping-save @{ target = 'Department'; expression = '[title]' } -Language en
        Assert-True ($r.Status -eq 400 -and $r.Body.error -like "Staging isn't in progress*Start staging*") $r.Body.error
        $r = Invoke-TApiLang POST control @{ action = 'delete' } -Language en
        Assert-Equal '400|Unknown action: delete' "$($r.Status)|$($r.Body.error)"
        $r = Invoke-TApiLang POST delete-job -Language en
        Assert-Equal '404|No such API: POST delete-job' "$($r.Status)|$($r.Body.error)"
        $r = Invoke-TApiLang GET status -Language en
        Assert-Equal 'Snapshot (ad.json)' $r.Body.adSource
        Assert-Equal 'スナップショット（ad.json）' (Invoke-TApiLang GET status -Language ja).Body.adSource
        Assert-Equal '' (Get-TCalls) '書き込まない'
    }
    finally { Set-CssLanguage ja }
}

Test-It 'API: 起動したときの言語が en なら、ヘッダーのない要求も英語。同期の制御のログも英語' {
    Reset-TGraph (New-TSchema)
    try {
        Set-CssLanguage en
        $script:LangShared = InModule { param($w, $s) New-CssWebShared -WorkspacePath $w -AdSnapshotPath $s } (Join-Path $tmp 'ws-lang-control'), $snapPath
        Set-CssLanguage ja
        Assert-Equal 'en' $script:LangShared.Language '起動したときの言語'
        $r = Invoke-TApiLang POST control @{ action = 'start' }
        Assert-Equal '200|Staging' "$($r.Status)|$($r.Body.status.staging.status)" $r.Body.error
        $log = Get-TLogText $r.Body
        Assert-True ($log -like '*Backed up the current schema: *' -and $log -like '*Paused the sync job (pause) (HTTP 204)*' -and $log -like '*Staging started.*') $log
        Assert-True ($log -notmatch '[\u3040-\u30ff]') "日本語が混ざらない: $log"
        $null = Invoke-TApiLang POST mapping-save @{ target = 'Department'; expression = '[title]' }
        $p = (Invoke-TApiLang GET plan -Query @{ action = 'publish' } -Language ja).Body
        Assert-Equal '変更後のルールを反映します|反映する' "$($p.title)|$($p.confirm)"
        Assert-True ($p.lines -contains '同期ジョブのルールを、変更後のルールに書き換えます（スキーマの PUT）。') ($p.lines -join ' ')
        $p = (Invoke-TApiLang GET plan -Query @{ action = 'publish' }).Body
        Assert-Equal 'Publish the proposed rules|Publish|Department' "$($p.title)|$($p.confirm)|$(@($p.changes).Target -join ',')"
        Assert-True ($p.lines -contains "Replaces the sync job's rules with the proposed rules (schema update, PUT).") ($p.lines -join ' ')
        $r = Invoke-TApiLang POST control @{ action = 'publish'; resume = 'none' }
        Assert-Equal '200|Published' "$($r.Status)|$($r.Body.status.staging.status)" $r.Body.error
        $log = Get-TLogText $r.Body
        Assert-True ($log -like '*Changes since staging started: 1*' -and $log -like '*Backed up the current schema before the PUT: *' -and $log -like '*Updated the schema (HTTP 204)*' -and $log -like '*Verified: the mappings were saved exactly as sent*') $log
        Assert-True ($log -notmatch '[\u3040-\u30ff]') "日本語が混ざらない: $log"
        $r = Invoke-TApiLang POST control @{ action = 'undo'; resume = 'restart' }
        Assert-Equal '200|Undone' "$($r.Status)|$($r.Body.status.staging.status)" $r.Body.error
        $log = Get-TLogText $r.Body
        Assert-True ($log -like '*Restarted the sync job from scratch (restart) (HTTP 204)*' -and $log -like '*Cleared the record of how far the job has synced*') $log
        Assert-True ($log -notmatch '[\u3040-\u30ff]') "日本語が混ざらない: $log"
        Assert-Equal 'POST pause,PUT schema,PUT schema,POST restart' (Get-TCalls)
    }
    finally { Set-CssLanguage ja }
}

Test-It '画面: app.html の __CSS_LANG__ を起動したときの言語にする（ja と en 以外は ja）' {
    $web = Join-Path $tmp 'web-lang'
    $null = New-Item -ItemType Directory -Force -Path $web
    [System.IO.File]::WriteAllText((Join-Path $web 'app.html'), '<html lang="__CSS_LANG__"><meta name="css-token" content="__CSS_TOKEN__"></html>')
    $s = [hashtable]::Synchronized(@{ WebRoot = $web; Token = 'AB12'; Language = 'en' })
    Assert-Equal '<html lang="en"><meta name="css-token" content="AB12"></html>' (InModule { param($s) Get-CssWebAppHtml -Shared $s } $s)
    $s.Language = '"><script>'
    Assert-Equal '<html lang="ja"><meta name="css-token" content="AB12"></html>' (InModule { param($s) Get-CssWebAppHtml -Shared $s } $s) 'ja と en 以外は ja'
    # 本物の app.html
    try {
        Set-CssLanguage en
        $s = InModule { param($w, $snap) New-CssWebShared -WorkspacePath $w -AdSnapshotPath $snap } (Join-Path $tmp 'ws-lang-html'), $snapPath
    }
    finally { Set-CssLanguage ja }
    $html = InModule { param($s) Get-CssWebAppHtml -Shared $s } $s
    Assert-True ($html -notmatch '__CSS_(LANG|TOKEN)__') 'プレースホルダーが残っていない'
    Assert-True ($html -match "name=`"css-token`" content=`"$($s.Token)`"") 'トークン'
    $template = [System.IO.File]::ReadAllText((Join-Path $s.WebRoot 'app.html'))
    if ($template -match '__CSS_LANG__') { Assert-True ($html -match '<html lang="en"') '起動したときの言語（en）' }
}

Test-It 'レポート: <html lang> とタイトルは差分の言語（Language）。なければ今の言語' {
    $web = Join-Path $tmp 'web-report-lang'
    $null = New-Item -ItemType Directory -Force -Path $web
    foreach ($n in 'primer.css', 'common.css', 'octicons.js', 'common.js') { [System.IO.File]::WriteAllText((Join-Path $web $n), '') }
    [System.IO.File]::WriteAllText((Join-Path $web 'report.html'), '<html lang="__CSS_LANG__"><title>__CSS_TITLE__</title><style>/*__CSS_PRIMER_CSS__*//*__CSS_COMMON_CSS__*/</style><script>/*__CSS_OCTICONS_JS__*//*__CSS_COMMON_JS__*/</script><script id="css-data" type="application/json">__CSS_DIFF_DATA__</script></html>')
    $at = '2026-12-18T09:30:00+09:00'
    $local = [datetimeoffset]::Parse($at).LocalDateTime
    $saved = InModule { $script:CssWebRoot }
    try {
        InModule { param($p) $script:CssWebRoot = $p } $web
        $render = { param($d) InModule { param($d) ConvertTo-CssReportHtml -Diff $d } $d }
        $diff = [pscustomobject]@{ Format = 'CloudSyncStaging.Diff/1'; Language = 'en'; Configuration = 'contoso.example'; GeneratedAt = $at; Users = @() }
        $html = & $render $diff
        Assert-True ($html.StartsWith('<html lang="en"><title>Cloud Sync diff report - contoso.example - ' + $local.ToString('yyyy-MM-dd HH:mm') + '</title>')) $html
        Assert-True ($html -notmatch '__CSS_') 'プレースホルダーが残っていない'
        Set-CssLanguage en
        $diff.Language = 'ja'
        $html = & $render $diff
        Assert-True ($html.StartsWith('<html lang="ja"><title>Cloud Sync 差分レポート - contoso.example - ' + $local.ToString('yyyy/MM/dd HH:mm') + '</title>')) "今の言語が en でも差分の言語: $html"
        $html = & $render ($diff | Select-Object * -ExcludeProperty Language)
        Assert-True ($html.StartsWith('<html lang="en"><title>Cloud Sync diff report')) "Language がなければ今の言語: $html"
        $diff.Language = '"><script>'
        Assert-True ((& $render $diff).StartsWith('<html lang="en">')) 'ja と en 以外の Language は使わない'
    }
    finally { InModule { param($p) $script:CssWebRoot = $p } $saved; Set-CssLanguage ja }
    # 本物の report.html（差分の全件のテストの結果を使う。-Group で飛ばしたときはない）
    if (-not $script:Diff) { return }
    $d = $script:Diff | Select-Object * -ExcludeProperty Language
    $d | Add-Member -NotePropertyName Language -NotePropertyValue 'en'
    $html = InModule { param($d) ConvertTo-CssReportHtml -Diff $d } $d
    Assert-True ($html -notmatch '__CSS_|/\*__CSS') 'プレースホルダーが残っていない（本物のテンプレート）'
    Assert-True ($html -match '<title>Cloud Sync diff report - ') '英語のタイトル'
    if ((InModule { Get-CssWebAsset 'report.html' }) -match '__CSS_LANG__') { Assert-True ($html -match '<html lang="en"') '本物のテンプレートの lang' }
}

Test-It '同期の制御のコマンド: 確認（ShouldProcess）、Write-Host、例外の文言を英語で出す' {
    Reset-TGraph (New-TSchema)
    $w = Join-Path $tmp 'ws-lang-cli'
    $tr = Join-Path $tmp 'whatif-en.txt'
    try {
        Set-CssLanguage en
        $null = Start-Transcript -LiteralPath $tr
        try { Start-CssStaging -WorkspacePath $w -WhatIf }
        finally { $null = Stop-Transcript }
        $text = [System.IO.File]::ReadAllText($tr)
        Assert-True ($text -like '*"contoso.example (AD2AADProvisioning.abc.def)"*') "確認の対象: $text"
        Assert-True ($text -like "*Back up the sync job's current rules (schema) to the workspace folder and pause the sync job (while it's paused, AD changes don't flow to Entra)*") "確認の操作: $text"
        Assert-Equal '' (Get-TCalls) '-WhatIf では書き込まない'

        $out = @(Start-CssStaging -WorkspacePath $w -Force 6>&1 | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { "$($_.MessageData)" }) -join "`n"
        Assert-True ($out -like '*Backed up the current schema: *' -and $out -like '*Paused the sync job (pause) (HTTP 204)*' -and $out -like '*Staging started. *') $out
        Assert-Throws { Start-CssStaging -WorkspacePath $w -Force 6>$null } 'Staging is already in progress (since *). Finish it with Publish-CssStaging or Undo-CssStaging*'

        Remove-Item -LiteralPath $tr -ErrorAction SilentlyContinue
        $null = Start-Transcript -LiteralPath $tr
        try { Publish-CssStaging -WorkspacePath $w -NoResume -WhatIf }
        finally { $null = Stop-Transcript }
        $text = [System.IO.File]::ReadAllText($tr)
        Assert-True ($text -like "*The rules haven't changed, so they won't be rewritten*") "Write-Host: $text"
        Assert-True ($text -like "*Leave the rules unchanged and keep the sync job paused (values in Entra don't change until you resume it)*") "確認の操作: $text"
        Assert-Equal 'POST pause' (Get-TCalls) '-WhatIf では書き込まない'

        Assert-Throws { InModule { Assert-CssGraphOk ([pscustomobject]@{ Ok = $false; Status = 401; Body = $null }) 'Getting the sync job status' } } 'Getting the sync job status failed: HTTP 401 (permissions may be missing: *'
        Assert-Throws { InModule { Test-CssGraphAllowed POST '/v1.0/users' } } "Rejected a Graph call that isn't on the allowlist: POST /v1.0/users"
        Assert-Equal 'keep the sync job paused (values in Entra don''t change until you resume it)' (InModule { Get-CssResumeText -NoResume })
    }
    finally {
        Set-CssLanguage ja
        Remove-Item -LiteralPath $tr -ErrorAction SilentlyContinue
    }
    Assert-Throws { Start-CssStaging -WorkspacePath $w -Force 6>$null } 'ステージング中です*'
}

Test-It '単体テストと全体実行: 専用のランスペースでも、始めた要求の言語で動かす' {
    # 本物のモジュールの代わりに、言語を記録するだけのモジュールを読み込ませる（Graph にも AD にも触れない）
    $fake = Join-Path $tmp 'fake-module'
    $null = New-Item -ItemType Directory -Force -Path $fake
    $psm = Join-Path $fake 'CloudSyncStaging.psm1'
    [System.IO.File]::WriteAllText($psm, @'
$script:CssLanguage = 'xx'
function Invoke-CssWebJobBody {
    param($Shared, $Job)
    $Job.Result = @{ language = $script:CssLanguage; phase = $Job.Progress.Phase }
    $Job.EndedAt = (Get-Date).ToString('o')
    $Job.State = 'done'
}
'@)
    Reset-TGraph (New-TSchema)
    try {
        $script:LangShared = InModule { param($w, $s) New-CssWebShared -WorkspacePath $w -AdSnapshotPath $s } (Join-Path $tmp 'ws-lang-job'), $snapPath
        $script:LangShared.ModulePath = $psm
        foreach ($case in @(@('en', 'en', 'Preparing'), @('', 'ja', '準備しています'), @('fr', 'ja', '準備しています'))) {
            $r = Invoke-TApiLang POST job-start @{ kind = 'user'; identity = 'u4' } -Language $case[0]
            Assert-Equal 200 $r.Status $r.Body.error
            $deadline = (Get-Date).AddSeconds(30)
            do { Start-Sleep -Milliseconds 100; $j = (Invoke-TApiLang GET job).Body } while ($j.state -eq 'running' -and (Get-Date) -lt $deadline)
            Assert-Equal "done|$($case[1])|$($case[2])" "$($j.state)|$($j.result.language)|$($j.result.phase)" "X-Css-Lang '$($case[0])': $($j.error)"
        }
        $script:LangShared.Job = @{ State = 'running'; Kind = 'diff' }
        $r = Invoke-TApiLang POST job-start @{ kind = 'user'; identity = 'u4' } -Language en
        Assert-Equal '400|A full run is in progress. Wait until it finishes, then try again' "$($r.Status)|$($r.Body.error)"
        $script:LangShared.Job = $null
    }
    finally { Set-CssLanguage ja }
}

Test-It 'サインイン: ブラウザーに出す画面の言語（<html lang> と文言）' {
    $auth = Join-Path $root 'src/CloudSyncStaging/Private/Auth.ps1'
    $i18n = Join-Path $root 'src/CloudSyncStaging/Private/I18n.ps1'
    $port = InModule { Get-CssLoopbackPort }
    # tools/Register-CssApp.ps1 と同じく I18n.ps1 と Auth.ps1 だけを読み込む
    $job = Start-ThreadJob -ArgumentList $auth, $i18n, $port -ScriptBlock {
        param($auth, $i18n, $port)
        . $i18n
        $script:CssLanguage = 'en'
        . $auth
        $q = Wait-CssLoopbackRedirect -Port $port -TimeoutSec 20
        "$($q['code'])"
    }
    try {
        $r = $null
        $deadline = (Get-Date).AddSeconds(10)
        while (-not $r -and (Get-Date) -lt $deadline) {
            try { $r = Invoke-WebRequest "http://localhost:$port/?code=abc&state=xyz" -TimeoutSec 5 } catch { Start-Sleep -Milliseconds 200 }
        }
        Assert-True ($r.Content -like '*<html lang="en">*' -and $r.Content -like '*Sign-in is complete. Close this tab and go back to PowerShell.*') $r.Content
        Assert-Equal 'abc' (Receive-Job $job -Wait -AutoRemoveJob)
        $job = $null
    }
    finally { if ($job) { $job | Stop-Job -ErrorAction SilentlyContinue; $job | Remove-Job -Force -ErrorAction SilentlyContinue } }
    try {
        Set-CssLanguage en
        $q = [System.Web.HttpUtility]::ParseQueryString('error=access_denied&error_description=AADSTS65004%3A+User+declined&state=s1')
        Assert-Throws { InModule { param($q) Resolve-CssAuthResponse -Query $q -ExpectedState 's1' } $q } 'Sign-in failed: access_denied AADSTS65004*'
        $q = [System.Web.HttpUtility]::ParseQueryString('code=c1&state=s1')
        Assert-Throws { InModule { param($q) Resolve-CssAuthResponse -Query $q -ExpectedState 'S1' -What 'Admin consent' } $q } "The state in the response doesn't match (Admin consent)*"
    }
    finally { Set-CssLanguage ja }
}

Test-It 'Pode: X-Css-Lang ヘッダーで API の言語が変わり、画面は起動したときの言語。トークンなどの確認はそのまま' {
    if (-not (Get-Module -ListAvailable Pode)) { Write-Host '      （Pode がないので飛ばします）'; return }
    $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
    $w = Join-Path $tmp 'ws-pode-lang'
    # 接続は形だけ（トークンがないので、Graph を呼ぶ前に「サインインしてください」の例外になる）
    $script = @"
`$ErrorActionPreference = 'Stop'
Import-Module '$($root -replace "'", "''")/src/CloudSyncStaging/CloudSyncStaging.psd1'
Set-CssLanguage en
& (Get-Module CloudSyncStaging) { `$script:CssConnection = [pscustomobject]@{ TenantId = 't'; ClientId = 'c'; ServicePrincipalId = '11111111-2222-3333-4444-555555555555'; ConfigurationName = 'contoso.example'; JobId = 'AD2AADProvisioning.abc.def' } }
Start-CssWebUI -WorkspacePath '$($w -replace "'", "''")' -AdSnapshotPath '$($snapPath -replace "'", "''")' -Port $port -NoBrowser
"@
    $sp = Join-Path $tmp 'pode-lang.ps1'
    Set-Content -LiteralPath $sp -Value $script -Encoding utf8
    $proc = Start-Process pwsh -ArgumentList '-NoProfile', '-File', $sp -PassThru -WindowStyle Hidden
    $http = [System.Net.Http.HttpClient]::new()
    try {
        $base = "http://127.0.0.1:$port"
        $html = $null
        $deadline = (Get-Date).AddSeconds(60)
        while (-not $html -and (Get-Date) -lt $deadline) { try { $html = $http.GetStringAsync("$base/").GetAwaiter().GetResult() } catch { Start-Sleep -Milliseconds 500 } }
        Assert-True $html '画面を返す'
        Assert-True ($html -notmatch '__CSS_(LANG|TOKEN)__') 'プレースホルダーが残っていない'
        if ([System.IO.File]::ReadAllText((Join-Path $root 'src/CloudSyncStaging/Web/app.html')) -match '__CSS_LANG__') { Assert-True ($html -match '<html lang="en"') '画面の既定の言語は起動したときの言語' }
        $token = [regex]::Match($html, 'name="css-token" content="([0-9A-F]{64})"').Groups[1].Value
        Assert-Equal 64 $token.Length 'トークン'
        $send = {
            param([string]$Method, [string]$Path, [hashtable]$Headers = @{}, [string]$Body)
            $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), "$base$Path")
            foreach ($k in $Headers.Keys) { $null = $req.Headers.TryAddWithoutValidation($k, $Headers[$k]) }
            if ($Body) { $req.Content = [System.Net.Http.StringContent]::new($Body, [System.Text.Encoding]::UTF8, 'application/json') }
            $res = $http.SendAsync($req).GetAwaiter().GetResult()
            [pscustomobject]@{ Code = [int]$res.StatusCode; Text = $res.Content.ReadAsStringAsync().GetAwaiter().GetResult() }
        }
        Assert-Equal 403 (& $send GET '/api/status' @{ 'X-Css-Lang' = 'en' }).Code 'トークンなし'
        Assert-Equal 403 (& $send GET '/api/status' @{ 'X-Css-Token' = $token; 'X-Css-Lang' = 'ja'; Origin = 'http://evil.example' }).Code 'ほかのサイトから'
        $st = (& $send GET '/api/status' @{ 'X-Css-Token' = $token }).Text | ConvertFrom-Json
        Assert-Equal 'Sign in first with Connect-CssGraph|Snapshot (ad.json)' "$($st.jobError)|$($st.adSource)" 'ヘッダーがなければ起動したときの言語'
        $st = (& $send GET '/api/status' @{ 'X-Css-Token' = $token; 'X-Css-Lang' = 'ja' }).Text | ConvertFrom-Json
        Assert-Equal '先に Connect-CssGraph でサインインしてください|スナップショット（ad.json）' "$($st.jobError)|$($st.adSource)" 'ja'
        $st = (& $send GET '/api/status' @{ 'X-Css-Token' = $token; 'X-Css-Lang' = 'fr' }).Text | ConvertFrom-Json
        Assert-Equal 'Sign in first with Connect-CssGraph' "$($st.jobError)" 'ja と en 以外は起動したときの言語'
        $r = & $send POST '/api/control' @{ 'X-Css-Token' = $token; 'X-Css-Lang' = 'ja' } '{"action":"x"}'
        Assert-Equal '400|知らない操作です: x' "$($r.Code)|$(($r.Text | ConvertFrom-Json).error)"
        $r = & $send POST '/api/control' @{ 'X-Css-Token' = $token; 'X-Css-Lang' = 'en' } '{"action":"x"}'
        Assert-Equal '400|Unknown action: x' "$($r.Code)|$(($r.Text | ConvertFrom-Json).error)"
        Assert-Equal 200 (& $send POST '/api/shutdown' @{ 'X-Css-Token' = $token } '{}').Code
        Assert-True ($proc.WaitForExit(30000)) '「終了」でサーバーが止まる'
    }
    finally {
        $http.Dispose()
        if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }
    }
}
