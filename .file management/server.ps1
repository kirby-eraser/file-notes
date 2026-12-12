$ErrorActionPreference = 'SilentlyContinue'
$appDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $appDir
$htmlFile = Join-Path $appDir 'app.html'
$notesFile = Join-Path $appDir 'data.json'
$port = 8765
$skip = @('.file management','$RECYCLE.BIN','System Volume Information','desktop.ini','Thumbs.db','.DS_Store','start.bat','server.ps1','app.html','data.json')

if (-not (Test-Path $notesFile)) {
    [System.IO.File]::WriteAllText($notesFile, '{}', (New-Object System.Text.UTF8Encoding($false)))
}

function Format-Size([double]$n) {
    $units = @('B','KB','MB','GB','TB')
    $i = 0
    while ($n -ge 1024 -and $i -lt 4) { $n = $n / 1024; $i++ }
    if ($i -eq 0) { return ('{0}B' -f [int]$n) }
    return ('{0:N1}{1}' -f $n, $units[$i])
}

function Scan-Node([string]$path, [string]$rel) {
    $dirs = @()
    $files = @()
    $size = 0
    $latest = [datetime]::MinValue
    foreach ($item in @(Get-ChildItem -LiteralPath $path -Force -ErrorAction SilentlyContinue)) {
        if ($skip -contains $item.Name) { continue }
        if ($item.PSIsContainer) {
            $childRel = if ($rel) { $rel + '/' + $item.Name } else { $item.Name }
            $dirs += Scan-Node $item.FullName $childRel
        } else {
            $size += $item.Length
            $files += $item.Name
            if ($item.LastWriteTime -gt $latest) { $latest = $item.LastWriteTime }
        }
    }
    $nm = if ($rel) { Split-Path -Leaf $path } else { Split-Path -Leaf $root }
    $lt = if ($latest -eq [datetime]::MinValue) { '' } else { $latest.ToString('MM-dd HH:mm') }
    return @{
        name = $nm
        rel = $rel
        size = $size
        sizeText = (Format-Size $size)
        count = $files.Count
        files = @($files)
        latest = $lt
        dirs = @($dirs)
    }
}

function Load-Notes {
    $raw = [System.IO.File]::ReadAllText($notesFile, [System.Text.Encoding]::UTF8)
    if ($raw -and $raw.Trim()) {
        try {
            $safe = $raw.Replace('"":', '"__root__":')
            return ($safe | ConvertFrom-Json)
        } catch { return [PSCustomObject]@{} }
    }
    return [PSCustomObject]@{}
}

function Save-Notes($h) {
    $safe = @{}
    foreach ($k in $h.Keys) {
        $kk = if ($k -eq '') { '__root__' } else { $k }
        $safe[$kk] = $h[$k]
    }
    [System.IO.File]::WriteAllText($notesFile, ($safe | ConvertTo-Json -Depth 10 -Compress), (New-Object System.Text.UTF8Encoding($false)))
}

function Notes-Hashtable {
    $h = @{}
    $o = Load-Notes
    foreach ($p in $o.PSObject.Properties) {
        $k = [string]$p.Name
        if ($k -eq '__root__') { $k = '' }
        $h[$k] = $p.Value
    }
    return $h
}

function Write-Response($stream, [string]$status, [string]$contentType, [byte[]]$bytes) {
    $header = $status + "`r`nContent-Type: " + $contentType + "`r`nContent-Length: " + $bytes.Length + "`r`nCache-Control: no-store`r`nConnection: close`r`n`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($header)
    $stream.Write($hb, 0, $hb.Length)
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
}

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $port)
$listener.Start()
Write-Host ('服务已启动: http://localhost:' + $port)
Write-Host '关闭此窗口即停止服务'
Start-Process ('http://localhost:' + $port)

while ($true) {
    $client = $listener.AcceptTcpClient()
    try {
        $stream = $client.GetStream()
        $client.ReceiveTimeout = 5000
        $stream.ReadTimeout = 5000
        $mem = New-Object System.IO.MemoryStream
        $buf = New-Object byte[] 8192
        $headerEnd = -1
        $contentLength = 0
        $deadline = (Get-Date).AddSeconds(5)
        while ((Get-Date) -lt $deadline) {
            $n = $stream.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            $mem.Write($buf, 0, $n)
            $arr = $mem.ToArray()
            if ($headerEnd -lt 0) {
                for ($i = 0; $i -lt $arr.Length - 3; $i++) {
                    if ($arr[$i] -eq 13 -and $arr[$i+1] -eq 10 -and $arr[$i+2] -eq 13 -and $arr[$i+3] -eq 10) {
                        $headerEnd = $i + 4
                        $ht = [System.Text.Encoding]::ASCII.GetString($arr, 0, $headerEnd - 4)
                        foreach ($line in ($ht -split "`r`n")) {
                            if ($line -match '^Content-Length:\s*(\d+)') { $contentLength = [int]$Matches[1] }
                        }
                        break
                    }
                }
            }
            if ($headerEnd -ge 0 -and $arr.Length -ge ($headerEnd + $contentLength)) { break }
        }
        if ($headerEnd -lt 0) { continue }
        $all = $mem.ToArray()
        $headerText = [System.Text.Encoding]::ASCII.GetString($all, 0, $headerEnd - 4)
        $lines = $headerText -split "`r`n"
        $parts = $lines[0] -split ' '
        $method = $parts[0]
        $path = $parts[1]
        if ($path -match '\?') { $path = $path -replace '\?.*$', '' }

        if ($path -eq '/' -or $path -eq '/index.html') {
            $html = [System.IO.File]::ReadAllText($htmlFile, [System.Text.Encoding]::UTF8)
            Write-Response $stream 'HTTP/1.1 200 OK' 'text/html; charset=utf-8' ([System.Text.Encoding]::UTF8.GetBytes($html))
        } elseif ($path -eq '/data') {
            $tree = Scan-Node $root ''
            $h = Notes-Hashtable
            $notesOut = @{}
            foreach ($k in $h.Keys) { $notesOut[$k] = $h[$k] }
            $payload = @{ tree = $tree; notes = $notesOut } | ConvertTo-Json -Depth 30 -Compress
            Write-Response $stream 'HTTP/1.1 200 OK' 'application/json; charset=utf-8' ([System.Text.Encoding]::UTF8.GetBytes($payload))
        } elseif ($path -eq '/note' -and $method -eq 'POST') {
            $body = [System.Text.Encoding]::UTF8.GetString($all, $headerEnd, $contentLength)
            $data = $body | ConvertFrom-Json
            $h = Notes-Hashtable
            $key = [string]$data.path
            $txt = [string]$data.text
            if ($txt) { $h[$key] = $txt } else { $h.Remove($key) }
            Save-Notes $h
            Write-Response $stream 'HTTP/1.1 200 OK' 'application/json; charset=utf-8' ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true}'))
        } elseif ($path -eq '/rename' -and $method -eq 'POST') {
            $body = [System.Text.Encoding]::UTF8.GetString($all, $headerEnd, $contentLength)
            $data = $body | ConvertFrom-Json
            $rel = [string]$data.path
            $newname = [string]$data.newname
            $newname = $newname.Trim()
            $result = @{ ok = $false; error = '' }
            if (-not $rel -or $rel -eq '') {
                $result.error = '不能重命名根目录'
            } elseif ($newname -eq '' -or $newname -match '[/\\]' -or $newname -eq '.' -or $newname -eq '..') {
                $result.error = '名称不合法（不能含斜杠，不能为空）'
            } else {
                $oldFull = Join-Path $root ($rel.Replace('/', '\'))
                if (-not (Test-Path -LiteralPath $oldFull)) {
                    $result.error = '原文件或文件夹不存在'
                } else {
                    $parent = Split-Path -Parent $oldFull
                    $newFull = Join-Path $parent $newname
                    if (Test-Path -LiteralPath $newFull) {
                        $result.error = '目标名称已存在'
                    } else {
                        try {
                            Rename-Item -LiteralPath $oldFull -NewName $newname -ErrorAction Stop
                            $newRel = $rel.Replace('/', '\')
                            $idx = $newRel.LastIndexOf('\')
                            if ($idx -ge 0) { $newRel = $newRel.Substring(0, $idx + 1) + $newname } else { $newRel = $newname }
                            $newRel = $newRel.Replace('\', '/')
                            $h = Notes-Hashtable
                            $h2 = @{}
                            foreach ($k in $h.Keys) {
                                if ($k -eq $rel) { $h2[$newRel] = $h[$k] }
                                elseif ($k.StartsWith($rel + '/')) { $h2[$newRel + $k.Substring($rel.Length)] = $h[$k] }
                                else { $h2[$k] = $h[$k] }
                            }
                            Save-Notes $h2
                            $result.ok = $true
                            $result.newpath = $newRel
                        } catch {
                            $result.error = $_.Exception.Message
                        }
                    }
                }
            }
            $payload = $result | ConvertTo-Json -Compress
            Write-Response $stream 'HTTP/1.1 200 OK' 'application/json; charset=utf-8' ([System.Text.Encoding]::UTF8.GetBytes($payload))
        } elseif ($path -eq '/open' -and $method -eq 'POST') {
            $body = [System.Text.Encoding]::UTF8.GetString($all, $headerEnd, $contentLength)
            $data = $body | ConvertFrom-Json
            $rel = [string]$data.path
            $result = @{ ok = $false; error = '' }
            if (-not $rel) {
                $result.error = '路径为空'
            } else {
                $full = [System.IO.Path]::GetFullPath((Join-Path $root ($rel.Replace('/', '\'))))
                $rootFull = [System.IO.Path]::GetFullPath($root)
                if (-not $full.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $result.error = '路径越界'
                } elseif (-not (Test-Path -LiteralPath $full)) {
                    $result.error = '文件不存在'
                } else {
                    try {
                        if (Test-Path -LiteralPath $full -PathType Container) {
                            Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + $full + '"') -ErrorAction Stop
                        } else {
                            Start-Process -FilePath $full -ErrorAction Stop
                        }
                        $result.ok = $true
                    } catch {
                        $result.error = $_.Exception.Message
                    }
                }
            }
            $payload = $result | ConvertTo-Json -Compress
            Write-Response $stream 'HTTP/1.1 200 OK' 'application/json; charset=utf-8' ([System.Text.Encoding]::UTF8.GetBytes($payload))
        } elseif ($path -eq '/reveal' -and $method -eq 'POST') {
            # 在资源管理器中打开并选中该项（文件/文件夹通用）
            $body = [System.Text.Encoding]::UTF8.GetString($all, $headerEnd, $contentLength)
            $data = $body | ConvertFrom-Json
            $rel = [string]$data.path
            $result = @{ ok = $false; error = '' }
            $full = [System.IO.Path]::GetFullPath((Join-Path $root ($rel.Replace('/', '\'))))
            $rootFull = [System.IO.Path]::GetFullPath($root)
            if (-not $full.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
                $result.error = '路径越界'
            } elseif (-not (Test-Path -LiteralPath $full)) {
                $result.error = '文件不存在'
            } else {
                try {
                    Start-Process -FilePath 'explorer.exe' -ArgumentList ('/select,"' + $full + '"') -ErrorAction Stop
                    $result.ok = $true
                } catch {
                    $result.error = $_.Exception.Message
                }
            }
            $payload = $result | ConvertTo-Json -Compress
            Write-Response $stream 'HTTP/1.1 200 OK' 'application/json; charset=utf-8' ([System.Text.Encoding]::UTF8.GetBytes($payload))
        } else {
            Write-Response $stream 'HTTP/1.1 404 Not Found' 'text/plain; charset=utf-8' ([System.Text.Encoding]::UTF8.GetBytes('not found'))
        }
    } catch {
        try {
            $msg = [System.Text.Encoding]::UTF8.GetBytes('server error: ' + $_.Exception.Message)
            Write-Response $stream 'HTTP/1.1 500 Internal Server Error' 'text/plain; charset=utf-8' $msg
        } catch {}
    } finally {
        $client.Close()
    }
}
