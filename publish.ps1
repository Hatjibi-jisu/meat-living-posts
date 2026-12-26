# Publishes the scheduled post for today to Instagram.
#   check    verify the token, the account and every scheduled file; posts nothing
#   post     publish the post dated today (Korea time) unless it is already on the account
#   refresh  extend the 60-day token and save it as the repository secret IG_TOKEN
param(
  [ValidateSet('check', 'post', 'refresh')][string]$Mode = 'check',
  [Parameter(Mandatory = $true)][string]$MediaBase,
  [string]$Account = 'meat_living',
  [string]$Api = 'https://graph.instagram.com',
  [string]$Version = 'v27.0',
  [string]$Today = [DateTime]::UtcNow.AddHours(9).ToString('yyyy-MM-dd'),
  [int]$PollSeconds = 30
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$token = $env:IG_TOKEN
if (-not $token) { throw 'IG_TOKEN is not set' }

function Invoke-Ig([string]$Method, [string]$Path, [hashtable]$Params = @{}) {
  $all = $Params + @{ access_token = $token }
  $form = ($all.GetEnumerator() | ForEach-Object { $_.Key + '=' + [uri]::EscapeDataString([string]$_.Value) }) -join '&'
  try {
    if ($Method -eq 'GET') { return Invoke-RestMethod -Uri "$Api/${Path}?$form" -TimeoutSec 60 }
    return Invoke-RestMethod -Method Post -Uri "$Api/$Path" -Body $form -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 60
  } catch {
    # Instagram explains the problem in the response body
    $why = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
    throw "$Method $Path failed: $($why.Replace($token, '***'))"
  }
}

function Read-Post([string]$Name) {
  $dir = Join-Path $PSScriptRoot "posts/$Name"
  $caption = [IO.File]::ReadAllText((Join-Path $dir 'caption.txt')).Replace("`r`n", "`n").Trim()
  $reel = Join-Path $dir 'reel.mp4'
  $isReel = Test-Path -LiteralPath $reel
  $files = @(if ($isReel) { Get-Item -LiteralPath $reel } else { Get-ChildItem -LiteralPath $dir -Filter *.jpg | Sort-Object Name })
  if ($caption.Length -gt 2200) { throw "$Name : caption is over 2200 characters" }
  if ([regex]::Matches($caption, '#\S+').Count -gt 30) { throw "$Name : more than 30 hashtags" }
  if (-not $isReel -and ($files.Count -lt 2 -or $files.Count -gt 20)) { throw "$Name : a carousel needs 2 to 20 images, found $($files.Count)" }
  # Instagram downloads the files itself, so each must already be public and identical to this copy
  $urls = foreach ($f in $files) {
    $url = "$MediaBase/posts/$Name/$($f.Name)"
    try { $r = Invoke-WebRequest -Uri $url -Method Head -UseBasicParsing -TimeoutSec 60 } catch { throw "$url is not reachable: $($_.Exception.Message)" }
    $type = [string]@($r.Headers['Content-Type'])[0]; $size = [long]@($r.Headers['Content-Length'])[0]
    $want = if ($isReel) { 'video/mp4' } else { 'image/jpeg' }
    if (-not $type.StartsWith($want)) { throw "$url has type $type, expected $want" }
    if ($size -ne $f.Length) { throw "$url is $size bytes, expected $($f.Length); the site may still be updating" }
    $url
  }
  @{ Name = $Name; Caption = $caption; IsReel = $isReel; Urls = @($urls) }
}

function New-Container([hashtable]$Params) {
  $c = (Invoke-Ig POST "$Version/$igId/media" $Params).id
  for ($i = 0; $i -lt 20; $i++) {
    $s = (Invoke-Ig GET "$Version/$c" @{ fields = 'status_code,status' })
    if ($s.status_code -eq 'FINISHED') { return $c }
    if ($s.status_code -ne 'IN_PROGRESS') { throw "Instagram could not process the media: $($s.status_code) $($s.status)" }
    Start-Sleep -Seconds $PollSeconds
  }
  throw 'Instagram was still processing the media at the time limit'
}

if ($Mode -eq 'refresh') {
  $r = Invoke-Ig GET 'refresh_access_token' @{ grant_type = 'ig_refresh_token' }
  if (-not $r.access_token) { throw 'No token in the refresh response' }
  if ($env:GITHUB_ACTIONS) { "::add-mask::$($r.access_token)" }
  if (-not $env:GH_TOKEN) { throw 'SECRETS_PAT is not set, so the new token cannot be saved' }
  gh secret set IG_TOKEN --repo $env:GITHUB_REPOSITORY --body $r.access_token
  if ($LASTEXITCODE -ne 0) { throw 'Saving the new token failed' }
  "Token extended for $([int]($r.expires_in / 86400)) days"
  return
}

$me = Invoke-Ig GET "$Version/me" @{ fields = 'user_id,username' }
if ($me.data) { $me = @($me.data)[0] }
if ($me.username -ne $Account) { throw "The token belongs to '$($me.username)', expected '$Account'" }
$igId = $me.user_id
$schedule = @(Import-Csv -LiteralPath (Join-Path $PSScriptRoot 'schedule.csv'))
if (@($schedule.date | Select-Object -Unique).Count -ne $schedule.Count) { throw 'schedule.csv has two posts on one date' }
"Account @$($me.username), today $Today, last scheduled date $(@($schedule.date | Sort-Object)[-1])"

if ($Mode -eq 'check') {
  foreach ($row in $schedule) {
    $p = Read-Post $row.post
    '{0}  {1,-18} {2}, {3} file(s), caption {4} characters' -f $row.date, $p.Name, $(if ($p.IsReel) { 'reel' } else { 'cards' }), $p.Urls.Count, $p.Caption.Length
  }
  'Check passed. Nothing was posted.'
  return
}

$row = $schedule | Where-Object { $_.date -eq $Today }
if (-not $row) { "Nothing scheduled for $Today"; return }
$post = Read-Post $row.post
# The first caption line identifies a post, so a repeated run never posts twice
$first = $post.Caption.Split("`n")[0].Trim()
$recent = @((Invoke-Ig GET "$Version/$igId/media" @{ fields = 'caption,permalink'; limit = 25 }).data)
$done = $recent | Where-Object { $_.caption -and $_.caption.Split("`n")[0].Trim() -eq $first } | Select-Object -First 1
if ($done) { "$($post.Name) is already posted: $($done.permalink)"; return }

if ($post.IsReel) {
  $container = New-Container @{ media_type = 'REELS'; video_url = $post.Urls[0]; caption = $post.Caption; share_to_feed = 'true' }
} else {
  $children = foreach ($u in $post.Urls) { New-Container @{ image_url = $u; is_carousel_item = 'true' } }
  $container = New-Container @{ media_type = 'CAROUSEL'; children = ($children -join ','); caption = $post.Caption }
}
$media = (Invoke-Ig POST "$Version/$igId/media_publish" @{ creation_id = $container }).id
"Posted $($post.Name): $((Invoke-Ig GET "$Version/$media" @{ fields = 'permalink' }).permalink)"
