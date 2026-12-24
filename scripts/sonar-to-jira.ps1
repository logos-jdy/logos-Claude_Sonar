# SonarQube 미해결 이슈를 Jira 티켓으로 등록하고, 해결된 이슈의 티켓은 완료로 옮긴다.
# 완료된 티켓의 이슈가 SonarQube에 아직 남아 있으면 할 일로 되돌린다. (Windows PowerShell 5.1)
# 환경 변수: SONAR_TOKEN, JIRA_EMAIL, JIRA_TOKEN
# 이미 등록된 이슈는 "sonar-<이슈 키>" 라벨로 찾아 건너뛴다.
param(
    [Parameter(Mandatory)][string]$SonarProject,
    [Parameter(Mandatory)][string]$JiraUrl,
    [Parameter(Mandatory)][string]$JiraProject,
    [string]$SonarUrl = 'http://localhost:9000',
    [string]$Severities = 'INFO,MINOR,MAJOR,CRITICAL,BLOCKER',
    [string]$ReportTask = '.scannerwork/report-task.txt',
    [string[]]$IssueTypeNames = @('작업', 'Task'),
    [int]$MaxNewTickets = 0, # 0이면 제한 없음
    [int]$TimeoutSec = 300,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$SonarUrl = $SonarUrl.TrimEnd('/')
$JiraUrl = $JiraUrl.TrimEnd('/')

function Invoke-Json([string]$Method, [string]$Url, [string]$Auth, $Body) {
    $req = @{ Method = $Method; Uri = $Url; UseBasicParsing = $true; TimeoutSec = 60
              Headers = @{ Authorization = $Auth; Accept = 'application/json' } }
    if ($null -ne $Body) {
        $req.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $Body -Depth 20 -Compress))
        $req.ContentType = 'application/json; charset=utf-8'
    }
    try { $res = Invoke-WebRequest @req }
    catch {
        $detail = if ($_.ErrorDetails) { $_.ErrorDetails.Message } else { '' }
        throw "$Method $(($Url -split '\?')[0]) failed: $($_.Exception.Message) $detail"
    }
    # PowerShell 5.1은 charset이 없으면 한글을 깨뜨리므로 직접 UTF-8로 읽는다.
    [Text.Encoding]::UTF8.GetString($res.RawContentStream.ToArray()) | ConvertFrom-Json
}

function New-LabelParagraph([string]$Label, [string]$Text) {
    @{ type = 'paragraph'; content = @(
        @{ type = 'text'; text = "${Label}: "; marks = @(@{ type = 'strong' }) }, @{ type = 'text'; text = $Text }) }
}

# 티켓을 지정한 상태 분류(done: 완료, new: 할 일)로 옮긴다. 실패해도 나머지 작업은 계속한다.
function Move-Ticket([string]$Ticket, [string]$Category, [string[]]$Names) {
    if ($DryRun) { Write-Host "DRY RUN: move $Ticket to $Category"; return }
    try {
        $url = "$JiraUrl/rest/api/3/issue/$Ticket/transitions"
        $found = @((Invoke-Json GET $url $jiraAuth).transitions | Where-Object { $_.to.statusCategory.key -eq $Category })
        if ($found.Count -eq 0) { throw "no transition to a '$Category' status" }
        $pick = @($found | Where-Object { $_.to.name -in $Names }) + $found | Select-Object -First 1
        Invoke-Json POST $url $jiraAuth @{ transition = @{ id = $pick.id } } | Out-Null
        Write-Host "Moved $Ticket to $Category"
    }
    catch { Write-Host "ERROR: could not move ${Ticket}: $($_.Exception.Message)"; $script:exitCode = 1 }
}

$severityNames = @{ BLOCKER = '긴급'; CRITICAL = '심각'; MAJOR = '중요'; MINOR = '낮음'; INFO = '참고' }

# 규칙별 한글 문구 (규칙<탭>문제<탭>해결 방법). 목록에 없는 규칙은 영어 원문을 쓴다.
$ruleTexts = @{}
foreach ($line in [IO.File]::ReadAllLines((Join-Path $PSScriptRoot 'sonar-rules-ko.tsv'), [Text.Encoding]::UTF8)) {
    $c = $line.Split("`t")
    if ($c.Count -eq 3) { $ruleTexts[$c[0]] = @{ Problem = $c[1]; Fix = $c[2] } }
}

function Get-RuleText([string]$Rule) {
    $repo, $key = $Rule -split ':', 2
    if ($repo -eq 'typescript') { $repo = 'javascript' }
    if ($ruleTexts.ContainsKey("${repo}:$key")) { return $ruleTexts["${repo}:$key"] }
    $ruleTexts[$key]
}

try {
    foreach ($name in 'SONAR_TOKEN', 'JIRA_EMAIL', 'JIRA_TOKEN') {
        if (-not [Environment]::GetEnvironmentVariable($name)) { throw "Environment variable $name is missing" }
    }
    $sonarAuth = "Bearer $env:SONAR_TOKEN"
    $jiraAuth = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${env:JIRA_EMAIL}:${env:JIRA_TOKEN}"))

    # 1. 서버의 분석 처리가 끝날 때까지 기다린다.
    if (-not (Test-Path $ReportTask)) { throw "$ReportTask not found. Run the SonarQube scan first." }
    $taskLine = Get-Content $ReportTask | Where-Object { $_ -like 'ceTaskId=*' } | Select-Object -First 1
    if (-not $taskLine) { throw "ceTaskId not found in $ReportTask" }
    $taskId = $taskLine.Substring('ceTaskId='.Length).Trim()
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        $status = (Invoke-Json GET "$SonarUrl/api/ce/task?id=$taskId" $sonarAuth).task.status
        if ($status -eq 'SUCCESS') { break }
        if ($status -notin 'PENDING', 'IN_PROGRESS') { throw "SonarQube analysis ended with status $status" }
        if ((Get-Date) -gt $deadline) { throw "SonarQube analysis did not finish in $TimeoutSec seconds" }
        Start-Sleep -Seconds 3
    }

    # 2. 미해결 이슈를 모두 읽는다.
    $issues = @()
    $page = 1
    do {
        $r = Invoke-Json GET ("$SonarUrl/api/issues/search?componentKeys=$([uri]::EscapeDataString($SonarProject))" +
            "&resolved=false&severities=$Severities&ps=500&p=$page") $sonarAuth
        $issues += @($r.issues)
        $page++
    } while (@($r.issues).Count -gt 0 -and $issues.Count -lt $r.paging.total)
    Write-Host "SonarQube issues ($Severities): $($issues.Count)"

    # 3. SonarQube에서 해결된 이슈의 티켓을 완료로 옮긴다.
    $script:exitCode = 0
    $open = @()
    $next = $null
    do {
        $query = @{ jql = "project = `"$JiraProject`" AND labels = sonarqube AND statusCategory != Done"; maxResults = 100; fields = @('labels') }
        if ($next) { $query.nextPageToken = $next }
        $found = Invoke-Json POST "$JiraUrl/rest/api/3/search/jql" $jiraAuth $query
        foreach ($t in @($found.issues)) {
            $label = @($t.fields.labels) | Where-Object { $_ -like 'sonar-*' } | Select-Object -First 1
            if ($label) { $open += @{ Ticket = $t.key; Issue = $label.Substring('sonar-'.Length) } }
        }
        $next = $found.nextPageToken
    } while ($next)
    $resolved = @{}
    for ($i = 0; $i -lt $open.Count; $i += 50) {
        $keys = ($open[$i..([Math]::Min($i + 49, $open.Count - 1))] | ForEach-Object { [uri]::EscapeDataString($_.Issue) }) -join ','
        $r = Invoke-Json GET ("$SonarUrl/api/issues/search?componentKeys=$([uri]::EscapeDataString($SonarProject))" +
            "&resolved=true&issues=$keys&ps=500") $sonarAuth
        foreach ($s in @($r.issues)) { if ($s) { $resolved[$s.key] = $true } }
    }
    $toClose = @($open | Where-Object { $resolved.ContainsKey($_.Issue) })
    Write-Host "Open tickets: $($open.Count), resolved in SonarQube: $($toClose.Count)"
    foreach ($c in $toClose) { Move-Ticket $c.Ticket 'done' '완료', 'Done' }
    if ($issues.Count -eq 0) { exit $exitCode }

    # 4. 이미 등록된 티켓을 찾는다.
    $known = @{}
    $doneTickets = @{}
    for ($i = 0; $i -lt $issues.Count; $i += 50) {
        $chunk = $issues[$i..([Math]::Min($i + 49, $issues.Count - 1))]
        $labels = ($chunk | ForEach-Object { '"sonar-' + $_.key + '"' }) -join ', '
        $next = $null
        do {
            $query = @{ jql = "project = `"$JiraProject`" AND labels in ($labels)"; maxResults = 100; fields = @('labels', 'status') }
            if ($next) { $query.nextPageToken = $next }
            $found = Invoke-Json POST "$JiraUrl/rest/api/3/search/jql" $jiraAuth $query
            foreach ($t in @($found.issues)) { 
                $isDone = $t.fields.status.statusCategory.key -eq 'done'
                foreach ($l in @($t.fields.labels)) {
                    if ($isDone -and $known.ContainsKey($l)) { continue }
                    $known[$l] = $t.key
                    if ($isDone) { $doneTickets[$l] = $t.key } else { $doneTickets.Remove($l) }
                }
            }
            $next = $found.nextPageToken
        } while ($next)
    }
    # 완료된 티켓인데 이슈가 남아 있으면 다시 연다.
    $toReopen = @($issues | Where-Object { $doneTickets.ContainsKey("sonar-$($_.key)") } | ForEach-Object { $doneTickets["sonar-$($_.key)"] })
    Write-Host "Done tickets still open in SonarQube: $($toReopen.Count)"
    foreach ($ticket in $toReopen) { Move-Ticket $ticket 'new' '할 일', 'To Do' }
    $new = @($issues | Where-Object { -not $known.ContainsKey("sonar-$($_.key)") })
    Write-Host "Already in Jira: $($issues.Count - $new.Count), new: $($new.Count)"
    if ($MaxNewTickets -gt 0 -and $new.Count -gt $MaxNewTickets) {
        Write-Host "Limiting this run to $MaxNewTickets tickets; the rest will be created by later builds."
        $new = @($new | Select-Object -First $MaxNewTickets)
    }
    if ($new.Count -eq 0) { exit $exitCode }

    # 5. 작업 유형을 찾는다. (사이트 언어에 따라 이름이 다르다)
    $meta = Invoke-Json GET "$JiraUrl/rest/api/3/issue/createmeta/$JiraProject/issuetypes" $jiraAuth
    $type = @($meta.issueTypes) | Where-Object { $_.name -in $IssueTypeNames } | Select-Object -First 1
    if (-not $type) { throw "Issue type not found. Available: $((@($meta.issueTypes) | ForEach-Object { $_.name }) -join ', ')" }

    # 6. 티켓을 만든다.
    foreach ($issue in $new) {
        $file = $issue.component.Substring($issue.component.IndexOf(':') + 1)
        $name = $file.Split('/')[-1]
        $at = if ($issue.line) { " $($issue.line)행" } else { '' }
        $level = if ($severityNames.ContainsKey($issue.severity)) { $severityNames[$issue.severity] } else { $issue.severity }
        $ko = Get-RuleText $issue.rule
        $problem = if ($ko) { $ko.Problem } else { $issue.message }
        $summary = "[$level] $problem ($name$at)" -replace '\s+', ' '
        if ($ko -and $issue.message -match 'Complexity from (\d+) to the (\d+) allowed') {
            $problem += " (현재 $($matches[1]), 기준 $($matches[2]))"
        }
        if ($summary.Length -gt 250) { $summary = $summary.Substring(0, 247) + '...' }
        if ($DryRun) { Write-Host "DRY RUN: $summary"; continue }
        $link = "$SonarUrl/project/issues?id=$([uri]::EscapeDataString($SonarProject))&issues=$($issue.key)&open=$($issue.key)"
        $content = @((New-LabelParagraph '문제' $problem), (New-LabelParagraph '위치' "$file$at"))
        if ($ko) { $content += New-LabelParagraph '해결 방법' $ko.Fix }
        $content += @{ type = 'paragraph'; content = @(@{ type = 'text'; text = 'SonarQube에서 보기'
            marks = @(@{ type = 'link'; attrs = @{ href = $link } }) }) }
        $created = Invoke-Json POST "$JiraUrl/rest/api/3/issue" $jiraAuth @{ fields = @{
            project = @{ key = $JiraProject }; issuetype = @{ id = $type.id }; summary = $summary
            labels = @('sonarqube', "sonar-$($issue.key)")
            description = @{ type = 'doc'; version = 1; content = $content }
        } }
        Write-Host "Created $($created.key): $file $($issue.line)"
    }
    exit $exitCode
}
catch {
    Write-Host "ERROR: $($_.Exception.Message)"
    exit 1
}
