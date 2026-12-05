# NexLoot Companion - Kern (Lesen/Schreiben der Addon-Dateien, Abgleich mit der Webapp)
# Laeuft mit Windows PowerShell 5.1 (in Windows enthalten) und PowerShell 7.

$script:NexInv = [Globalization.CultureInfo]::InvariantCulture
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

# ---------------------------------------------------------------------------------------------
# Lua (SavedVariables) lesen
# ---------------------------------------------------------------------------------------------
class NexLuaReader {
    [System.Text.RegularExpressions.MatchCollection] $Toks
    [int] $Pos

    NexLuaReader([string] $src) {
        $pattern = '(?<c>--[^\r\n]*)|(?<s>"(?:[^"\\]|\\.)*")|(?<n>-?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)|(?<p>[{}\[\]=,;])|(?<i>[A-Za-z_][A-Za-z0-9_]*)|(?<x>\S)'
        $this.Toks = [regex]::Matches($src, $pattern, [System.Text.RegularExpressions.RegexOptions]::Singleline)
        $this.Pos = 0
    }

    [System.Text.RegularExpressions.Match] Next() {
        while ($this.Pos -lt $this.Toks.Count) {
            $m = $this.Toks[$this.Pos]
            $this.Pos++
            if (-not $m.Groups['c'].Success) { return $m }
        }
        return $null
    }

    [System.Text.RegularExpressions.Match] Peek() {
        $save = $this.Pos
        $m = $this.Next()
        $this.Pos = $save
        return $m
    }

    [void] Expect([string] $p) {
        $m = $this.Next()
        if ($null -eq $m -or $m.Value -ne $p) {
            $got = '(Ende)'
            if ($null -ne $m) { $got = $m.Value }
            throw "Lua: '$p' erwartet, gefunden: $got"
        }
    }

    static [string] Unescape([string] $s) {
        $inner = $s.Substring(1, $s.Length - 2)
        if ($inner.IndexOf('\') -lt 0) { return $inner }
        $sb = New-Object System.Text.StringBuilder
        $i = 0
        while ($i -lt $inner.Length) {
            $ch = $inner[$i]
            if ($ch -ne '\' -or $i + 1 -ge $inner.Length) { [void]$sb.Append($ch); $i++; continue }
            $n = $inner[$i + 1]
            if ([char]::IsDigit($n)) {
                $j = $i + 1
                $num = ''
                while ($j -lt $inner.Length -and $num.Length -lt 3 -and [char]::IsDigit($inner[$j])) { $num += $inner[$j]; $j++ }
                [void]$sb.Append([char][int]$num)
                $i = $j
                continue
            }
            switch -CaseSensitive ([string]$n) {
                'n' { [void]$sb.Append("`n") }
                't' { [void]$sb.Append("`t") }
                'r' { [void]$sb.Append("`r") }
                'a' { [void]$sb.Append([char]7) }
                'b' { [void]$sb.Append([char]8) }
                'f' { [void]$sb.Append([char]12) }
                'v' { [void]$sb.Append([char]11) }
                "`r" {
                    [void]$sb.Append("`n")
                    if ($i + 2 -lt $inner.Length -and $inner[$i + 2] -eq "`n") { $i++ }
                }
                "`n" { [void]$sb.Append("`n") }
                default { [void]$sb.Append($n) }
            }
            $i += 2
        }
        return $sb.ToString()
    }

    [object] Value() {
        $m = $this.Next()
        if ($null -eq $m) { throw 'Lua: Wert erwartet, Dateiende gefunden' }
        if ($m.Groups['s'].Success) { return [NexLuaReader]::Unescape($m.Value) }
        if ($m.Groups['n'].Success) {
            $v = $m.Value
            if ($v -match '^-?\d+$' -and $v.Length -lt 19) { return [long]::Parse($v, [Globalization.CultureInfo]::InvariantCulture) }
            return [double]::Parse($v, [Globalization.CultureInfo]::InvariantCulture)
        }
        if ($m.Groups['i'].Success) {
            if ($m.Value -ceq 'true') { return $true }
            if ($m.Value -ceq 'false') { return $false }
            if ($m.Value -ceq 'nil') { return $null }
            throw "Lua: unerwartetes Wort '$($m.Value)'"
        }
        if ($m.Value -eq '{') { return $this.Table() }
        throw "Lua: unerwartetes Zeichen '$($m.Value)'"
    }

    [object] Table() {
        $keys = New-Object System.Collections.ArrayList
        $vals = New-Object System.Collections.ArrayList
        $n = 0
        while ($true) {
            $t = $this.Peek()
            if ($null -eq $t) { throw 'Lua: "}" fehlt' }
            if ($t.Value -eq '}') { [void]$this.Next(); break }
            $key = $null
            if ($t.Value -eq '[') {
                [void]$this.Next()
                $key = $this.Value()
                $this.Expect(']')
                $this.Expect('=')
            } elseif ($t.Groups['i'].Success -and $t.Value -cne 'true' -and $t.Value -cne 'false' -and $t.Value -cne 'nil') {
                $save = $this.Pos
                [void]$this.Next()
                $eq = $this.Peek()
                if ($null -ne $eq -and $eq.Value -eq '=') { [void]$this.Next(); $key = $t.Value } else { $this.Pos = $save }
            }
            if ($null -eq $key) { $n++; $key = [long]$n }
            $val = $this.Value()
            if ($null -ne $val) { [void]$keys.Add($key); [void]$vals.Add($val) }
            $sep = $this.Peek()
            if ($null -ne $sep -and ($sep.Value -eq ',' -or $sep.Value -eq ';')) { [void]$this.Next() }
        }
        # Liste (Schluessel 1..n) oder Tabelle mit Namen
        $isList = $keys.Count -gt 0
        for ($k = 0; $k -lt $keys.Count -and $isList; $k++) {
            $kk = $keys[$k]
            if (-not ($kk -is [long] -or $kk -is [int] -or $kk -is [double])) { $isList = $false; break }
        }
        if ($isList) {
            $byIdx = @{}
            foreach ($k in 0..($keys.Count - 1)) { $byIdx[[long]$keys[$k]] = $vals[$k] }
            for ($k = 1; $k -le $keys.Count; $k++) { if (-not $byIdx.ContainsKey([long]$k)) { $isList = $false; break } }
            if ($isList) {
                $list = New-Object System.Collections.ArrayList
                for ($k = 1; $k -le $keys.Count; $k++) { [void]$list.Add($byIdx[[long]$k]) }
                return $list
            }
        }
        $map = New-Object System.Collections.Specialized.OrderedDictionary
        for ($k = 0; $k -lt $keys.Count; $k++) {
            $kk = $keys[$k]
            if ($kk -is [double]) { $kk = ([double]$kk).ToString('R', [Globalization.CultureInfo]::InvariantCulture) }
            $map[[string]$kk] = $vals[$k]
        }
        return $map
    }
}

# Liest "NexLootDB = { ... }" aus dem Text einer SavedVariables-Datei
function ConvertFrom-NexLua([string] $Text, [string] $Name = 'NexLootDB') {
    $m = [regex]::Match($Text, '(?m)^\s*' + [regex]::Escape($Name) + '\s*=\s*')
    if (-not $m.Success) { return $null }
    $reader = [NexLuaReader]::new($Text.Substring($m.Index + $m.Length))
    $v = $reader.Value()
    return , $v
}

# ---------------------------------------------------------------------------------------------
# Lua schreiben (WebData.lua)
# ---------------------------------------------------------------------------------------------
function ConvertTo-NexLuaString([string] $s) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    foreach ($ch in $s.ToCharArray()) {
        $c = [int]$ch
        if ($ch -eq '\') { [void]$sb.Append('\\') }
        elseif ($ch -eq '"') { [void]$sb.Append('\"') }
        elseif ($c -eq 10) { [void]$sb.Append('\n') }
        elseif ($c -eq 13) { [void]$sb.Append('\r') }
        elseif ($c -lt 32 -or $c -eq 127) { [void]$sb.Append('\' + $c.ToString($script:NexInv)) }
        else { [void]$sb.Append($ch) }
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Format-NexNumber($v) {
    if ($v -is [double] -or $v -is [single] -or $v -is [decimal]) {
        $d = [double]$v
        if ([math]::Floor($d) -eq $d -and [math]::Abs($d) -lt 1e15) { return ([long]$d).ToString($script:NexInv) }
        return $d.ToString('R', $script:NexInv)
    }
    return ([long]$v).ToString($script:NexInv)
}

function Test-NexNumber($v) {
    return ($v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal] -or $v -is [single] -or $v -is [int16] -or $v -is [byte])
}

function Get-NexSortedKeys($dict) {
    $keys = New-Object 'System.Collections.Generic.List[string]'
    foreach ($k in $dict.Keys) { $keys.Add([string]$k) }
    $keys.Sort([StringComparer]::Ordinal)
    return , $keys
}

function Write-NexLuaValue($sb, $v, [int] $depth) {
    if ($null -eq $v) { [void]$sb.Append('nil'); return }
    if ($v -is [bool]) { if ($v) { [void]$sb.Append('true') } else { [void]$sb.Append('false') }; return }
    if (Test-NexNumber $v) { [void]$sb.Append((Format-NexNumber $v)); return }
    if ($v -is [string]) { [void]$sb.Append((ConvertTo-NexLuaString $v)); return }
    $ind = "`t" * ($depth + 1)
    if ($v -is [System.Collections.IDictionary]) {
        [void]$sb.Append("{`n")
        foreach ($k in (Get-NexSortedKeys $v)) {
            [void]$sb.Append($ind)
            if ($k -match '^-?\d{1,15}$') { [void]$sb.Append('[' + $k + '] = ') } else { [void]$sb.Append('[' + (ConvertTo-NexLuaString $k) + '] = ') }
            Write-NexLuaValue $sb $v[$k] ($depth + 1)
            [void]$sb.Append(",`n")
        }
        [void]$sb.Append(("`t" * $depth) + '}')
        return
    }
    if ($v -is [System.Collections.IEnumerable]) {
        [void]$sb.Append("{`n")
        foreach ($x in $v) {
            [void]$sb.Append($ind)
            Write-NexLuaValue $sb $x ($depth + 1)
            [void]$sb.Append(",`n")
        }
        [void]$sb.Append(("`t" * $depth) + '}')
        return
    }
    [void]$sb.Append((ConvertTo-NexLuaString ([string]$v)))
}

function ConvertTo-NexLua($v) {
    $sb = New-Object System.Text.StringBuilder
    Write-NexLuaValue $sb $v 0
    return $sb.ToString()
}

# ---------------------------------------------------------------------------------------------
# JSON (eigener, sortierter Writer: gleiche Daten = gleicher Text = gleicher Hash)
# ---------------------------------------------------------------------------------------------
function ConvertTo-NexJsonString([string] $s) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    foreach ($ch in $s.ToCharArray()) {
        $c = [int]$ch
        if ($ch -eq '"') { [void]$sb.Append('\"') }
        elseif ($ch -eq '\') { [void]$sb.Append('\\') }
        elseif ($c -lt 32 -or $c -eq 0x2028 -or $c -eq 0x2029) { [void]$sb.Append('\u' + $c.ToString('x4')) }
        else { [void]$sb.Append($ch) }
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Write-NexJsonValue($sb, $v) {
    if ($null -eq $v) { [void]$sb.Append('null'); return }
    if ($v -is [bool]) { if ($v) { [void]$sb.Append('true') } else { [void]$sb.Append('false') }; return }
    if (Test-NexNumber $v) { [void]$sb.Append((Format-NexNumber $v)); return }
    if ($v -is [string]) { [void]$sb.Append((ConvertTo-NexJsonString $v)); return }
    if ($v -is [System.Collections.IDictionary]) {
        [void]$sb.Append('{')
        $first = $true
        foreach ($k in (Get-NexSortedKeys $v)) {
            if (-not $first) { [void]$sb.Append(',') }
            $first = $false
            [void]$sb.Append((ConvertTo-NexJsonString $k))
            [void]$sb.Append(':')
            Write-NexJsonValue $sb $v[$k]
        }
        [void]$sb.Append('}')
        return
    }
    if ($v -is [System.Management.Automation.PSCustomObject]) { Write-NexJsonValue $sb (ConvertTo-NexPlain $v); return }
    if ($v -is [System.Collections.IEnumerable]) {
        [void]$sb.Append('[')
        $first = $true
        foreach ($x in $v) {
            if (-not $first) { [void]$sb.Append(',') }
            $first = $false
            Write-NexJsonValue $sb $x
        }
        [void]$sb.Append(']')
        return
    }
    [void]$sb.Append((ConvertTo-NexJsonString ([string]$v)))
}

function ConvertTo-NexJson($v) {
    $sb = New-Object System.Text.StringBuilder
    Write-NexJsonValue $sb $v
    return $sb.ToString()
}

# PSCustomObject (aus ConvertFrom-Json) -> OrderedDictionary / ArrayList
function ConvertTo-NexPlain($v) {
    if ($null -eq $v) { return $null }
    if ($v -is [System.Management.Automation.PSCustomObject]) {
        $map = New-Object System.Collections.Specialized.OrderedDictionary
        foreach ($p in $v.PSObject.Properties) { $map[$p.Name] = ConvertTo-NexPlain $p.Value }
        return $map
    }
    if ($v -is [System.Collections.IDictionary]) {
        $map = New-Object System.Collections.Specialized.OrderedDictionary
        foreach ($k in $v.Keys) { $map[[string]$k] = ConvertTo-NexPlain $v[$k] }
        return $map
    }
    if ($v -is [string]) { return $v }
    if ($v -is [System.Collections.IEnumerable]) {
        $list = New-Object System.Collections.ArrayList
        foreach ($x in $v) { [void]$list.Add((ConvertTo-NexPlain $x)) }
        return , $list
    }
    return $v
}

# Eigener JSON-Leser (gleiches Verhalten in PowerShell 5.1 und 7, keine Groessenbegrenzung)
class NexJsonReader {
    [System.Text.RegularExpressions.MatchCollection] $Toks
    [int] $Pos

    NexJsonReader([string] $src) {
        $pattern = '(?<s>"(?:[^"\\]|\\.)*")|(?<n>-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)|(?<p>[{}\[\]:,])|(?<i>true|false|null)|(?<x>\S)'
        $this.Toks = [regex]::Matches($src, $pattern)
        $this.Pos = 0
    }

    [System.Text.RegularExpressions.Match] Next() {
        if ($this.Pos -ge $this.Toks.Count) { throw 'JSON: unerwartetes Ende' }
        $m = $this.Toks[$this.Pos]
        $this.Pos++
        return $m
    }

    static [string] Unescape([string] $s) {
        $inner = $s.Substring(1, $s.Length - 2)
        if ($inner.IndexOf('\') -lt 0) { return $inner }
        $sb = New-Object System.Text.StringBuilder
        $k = 0
        while ($k -lt $inner.Length) {
            $ch = $inner[$k]
            if ($ch -ne '\') { [void]$sb.Append($ch); $k++; continue }
            $e = $inner[$k + 1]
            switch -CaseSensitive ([string]$e) {
                'n' { [void]$sb.Append("`n") }
                't' { [void]$sb.Append("`t") }
                'r' { [void]$sb.Append("`r") }
                'b' { [void]$sb.Append([char]8) }
                'f' { [void]$sb.Append([char]12) }
                'u' { [void]$sb.Append([char][Convert]::ToInt32($inner.Substring($k + 2, 4), 16)); $k += 4 }
                default { [void]$sb.Append($e) }
            }
            $k += 2
        }
        return $sb.ToString()
    }

    [object] Value() {
        $m = $this.Next()
        if ($m.Groups['s'].Success) { return [NexJsonReader]::Unescape($m.Value) }
        if ($m.Groups['n'].Success) {
            $v = $m.Value
            if ($v -match '^-?\d+$' -and $v.Length -lt 19) { return [long]::Parse($v, [Globalization.CultureInfo]::InvariantCulture) }
            return [double]::Parse($v, [Globalization.CultureInfo]::InvariantCulture)
        }
        if ($m.Groups['i'].Success) {
            if ($m.Value -ceq 'true') { return $true }
            if ($m.Value -ceq 'false') { return $false }
            return $null
        }
        if ($m.Value -eq '{') {
            $map = New-Object System.Collections.Specialized.OrderedDictionary
            if ($this.Toks[$this.Pos].Value -eq '}') { $this.Pos++; return $map }
            while ($true) {
                $k = $this.Next()
                if (-not $k.Groups['s'].Success) { throw 'JSON: Name erwartet' }
                if ($this.Next().Value -ne ':') { throw 'JSON: ":" erwartet' }
                $map[[NexJsonReader]::Unescape($k.Value)] = $this.Value()
                $sep = $this.Next().Value
                if ($sep -eq '}') { break }
                if ($sep -ne ',') { throw 'JSON: "," oder "}" erwartet' }
            }
            return $map
        }
        if ($m.Value -eq '[') {
            $list = New-Object System.Collections.ArrayList
            if ($this.Toks[$this.Pos].Value -eq ']') { $this.Pos++; return $list }
            while ($true) {
                [void]$list.Add($this.Value())
                $sep = $this.Next().Value
                if ($sep -eq ']') { break }
                if ($sep -ne ',') { throw 'JSON: "," oder "]" erwartet' }
            }
            return $list
        }
        throw "JSON: unerwartetes Zeichen '$($m.Value)'"
    }
}

function ConvertFrom-NexJson([string] $Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $r = [NexJsonReader]::new($Text)
    $v = $r.Value()
    return , $v
}

function Get-NexSha256([string] $Text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))
        return ([BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

# ---------------------------------------------------------------------------------------------
# NexLoot-Daten vereinheitlichen
# ---------------------------------------------------------------------------------------------
function Get-NexField($d, [string] $k) {
    if ($null -eq $d -or -not ($d -is [System.Collections.IDictionary])) { return $null }
    if ($d.Contains($k)) { return , $d[$k] }
    return $null
}

function ConvertTo-NexList($v) {
    $list = New-Object System.Collections.ArrayList
    if ($null -eq $v) { return , $list }
    if ($v -is [System.Collections.IDictionary]) {
        # Tabelle mit Luecken: nach Zahlen sortiert
        $pairs = @()
        foreach ($k in $v.Keys) { $n = 0L; if ([long]::TryParse([string]$k, [ref]$n)) { $pairs += , @($n, $v[$k]) } }
        foreach ($p in ($pairs | Sort-Object { $_[0] })) { [void]$list.Add($p[1]) }
        return , $list
    }
    if ($v -is [string]) { return , $list }
    foreach ($x in $v) { [void]$list.Add($x) }
    return , $list
}

function ConvertTo-NexMap($v) {
    $map = New-Object System.Collections.Specialized.OrderedDictionary
    if ($v -is [System.Collections.IDictionary]) { foreach ($k in $v.Keys) { $map[[string]$k] = $v[$k] } }
    elseif ($v -is [System.Collections.IEnumerable] -and -not ($v -is [string])) {
        $i = 0
        foreach ($x in $v) { $i++; $map[[string]$i] = $x }
    }
    return $map
}

function Get-NexLong($v, [long] $default = 0) {
    if ($null -eq $v) { return $default }
    if (Test-NexNumber $v) { return [long][math]::Floor([double]$v) }
    $n = 0L
    if ([long]::TryParse([string]$v, [ref]$n)) { return $n }
    return $default
}

# Namen aus { Name = true } (Lua) bzw. [ Name, ... ] (JSON) -> sortierte Liste ohne Doppelte
function Get-NexNames($v) {
    $set = New-Object 'System.Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal)
    if ($v -is [System.Collections.IDictionary]) {
        foreach ($k in $v.Keys) { if ($v[$k] -eq $true -and ([string]$k) -ne '') { [void]$set.Add([string]$k) } }
    } elseif ($v -is [System.Collections.IEnumerable] -and -not ($v -is [string])) {
        foreach ($n in $v) { if ($n -is [string] -and $n -ne '') { [void]$set.Add($n) } }
    }
    $list = New-Object System.Collections.ArrayList
    foreach ($n in $set) { [void]$list.Add($n) }
    return , $list
}

# 1.13: Beitritte { Name = Unix-Zeit } (NexLoot 0.50: NexLootDB.joined; Webapp: data.joined) - sortiert, nur gueltige
function ConvertTo-NexJoined($raw) {
    $out = New-Object System.Collections.Specialized.OrderedDictionary
    $m = ConvertTo-NexMap $raw
    foreach ($n in (Get-NexSortedKeys $m)) {
        $v = $m[$n]
        if (([string]$n).Length -lt 2 -or -not (Test-NexNumber $v)) { continue }
        $t = [long][math]::Floor([double]$v)
        if ($t -gt 0) { $out[[string]$n] = $t }
    }
    return , $out
}
# zwei Staende zusammen: bei zwei Werten gilt der fruehere (wie im Addon)
function Merge-NexJoined($a, $b) {
    $all = New-Object 'System.Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal)
    foreach ($src in @($a, $b)) { if ($null -ne $src) { foreach ($k in $src.Keys) { [void]$all.Add([string]$k) } } }
    $out = New-Object System.Collections.Specialized.OrderedDictionary
    foreach ($k in $all) {
        $v = 0L
        foreach ($src in @($a, $b)) {
            if ($null -ne $src -and $src.Contains($k)) { $x = Get-NexLong $src[$k]; if ($x -gt 0 -and ($v -eq 0 -or $x -lt $v)) { $v = $x } }
        }
        if ($v -gt 0) { $out[$k] = $v }
    }
    return , $out
}

# 1.13: Rerolls { Alt = { to = Neu ("" = aufgehoben), at, by } } (NexLoot 0.50: NexLootDB.moved; Webapp: data.moved)
function ConvertTo-NexMoved($raw) {
    $out = New-Object System.Collections.Specialized.OrderedDictionary
    $m = ConvertTo-NexMap $raw
    foreach ($n in (Get-NexSortedKeys $m)) {
        $x = $m[$n]
        if (-not ($x -is [System.Collections.IDictionary]) -or ([string]$n).Length -lt 2) { continue }
        $at = Get-NexField $x 'at'; $to = Get-NexField $x 'to'
        if (-not (Test-NexNumber $at) -or [double]$at -le 0) { continue }
        if ($null -eq $to) { $to = '' }
        $o = [ordered]@{ to = [string]$to; at = [long][math]::Floor([double]$at) }
        $by = Get-NexField $x 'by'; if ($by -is [string] -and $by -ne '') { $o['by'] = $by }
        $out[[string]$n] = $o
    }
    return , $out
}
# zwei Staende zusammen: je alter Charakter gilt der neuere Eintrag
function Merge-NexMoved($a, $b) {
    $all = New-Object 'System.Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal)
    foreach ($src in @($a, $b)) { if ($null -ne $src) { foreach ($k in $src.Keys) { [void]$all.Add([string]$k) } } }
    $out = New-Object System.Collections.Specialized.OrderedDictionary
    foreach ($k in $all) {
        $best = $null
        foreach ($src in @($a, $b)) {
            if ($null -eq $src -or -not $src.Contains($k)) { continue }
            $x = $src[$k]
            if ($null -eq $best -or (Get-NexLong $x['at']) -gt (Get-NexLong $best['at']) -or ((Get-NexLong $x['at']) -eq (Get-NexLong $best['at']) -and [string]::CompareOrdinal([string]$x['to'], [string]$best['to']) -gt 0)) { $best = $x }
        }
        if ($null -ne $best) { $out[$k] = $best }
    }
    return , $out
}

# NexLootDB (aus der SavedVariables-Datei) bzw. Webapp-Daten -> einheitlicher Stand
function ConvertTo-NexState($db, [long] $rev = -1) {
    if (-not ($db -is [System.Collections.IDictionary])) { return $null }
    $st = New-Object System.Collections.Specialized.OrderedDictionary
    if ($rev -ge 0) { $st['rev'] = $rev } else { $st['rev'] = Get-NexLong (Get-NexField $db 'rev') }
    $coins = New-Object System.Collections.Specialized.OrderedDictionary
    $c = ConvertTo-NexMap (Get-NexField $db 'coins')
    foreach ($k in $c.Keys) { $coins[$k] = Get-NexLong $c[$k] }
    $st['coins'] = $coins
    $hist = New-Object System.Collections.ArrayList
    foreach ($h in (ConvertTo-NexList (Get-NexField $db 'history'))) {
        if (-not ($h -is [System.Collections.IDictionary])) { continue }
        $e = New-Object System.Collections.Specialized.OrderedDictionary
        $e['t'] = Get-NexLong (Get-NexField $h 't')
        $e['name'] = [string](Get-NexField $h 'name')
        $e['id'] = Get-NexLong (Get-NexField $h 'id')
        $e['cost'] = Get-NexLong (Get-NexField $h 'cost')
        $e['key'] = [string](Get-NexField $h 'key')
        $s = Get-NexField $h 's'
        if ($null -ne $s) { $e['s'] = Get-NexLong $s }
        $why = Get-NexField $h 'why' # Grund bei Coin-Aenderungen (ab NexLoot 0.15)
        if ($why -is [string] -and $why -ne '') { $e['why'] = $why }
        $pl = Get-NexField $h 'p' # wer "Coins fuer die Gruppe" bekommen hat (ab NexLoot 0.22)
        if ($null -ne $pl) {
            $names = New-Object System.Collections.ArrayList
            foreach ($n in (ConvertTo-NexList $pl)) { if ($n -is [string] -and $n -ne '') { [void]$names.Add($n) } }
            if ($names.Count -gt 0) { $e['p'] = $names }
        }
        if ($e['name'] -and $e['key']) { [void]$hist.Add($e) }
    }
    $st['history'] = $hist
    $st['lastDecay'] = Get-NexLong (Get-NexField $db 'lastDecay')
    $sess = New-Object System.Collections.ArrayList
    $votes = New-Object System.Collections.ArrayList
    foreach ($e in (ConvertTo-NexList (Get-NexField $db 'sessions'))) {
        if (-not ($e -is [System.Collections.IDictionary])) { continue }
        $x = New-Object System.Collections.Specialized.OrderedDictionary
        foreach ($k in @('sid', 'start', 'stop', 'at')) { $v = Get-NexField $e $k; if ($null -ne $v) { $x[$k] = Get-NexLong $v } }
        foreach ($k in @('host', 'name')) { $v = Get-NexField $e $k; if ($null -ne $v) { $x[$k] = [string]$v } }
        $items = New-Object System.Collections.ArrayList
        $sessVotes = New-Object System.Collections.ArrayList
        foreach ($it in (ConvertTo-NexList (Get-NexField $e 'items'))) {
            if (-not ($it -is [System.Collections.IDictionary])) { continue }
            $y = New-Object System.Collections.Specialized.OrderedDictionary
            $v = Get-NexField $it 'id'; if ($null -ne $v) { $y['id'] = Get-NexLong $v }
            foreach ($k in @('w', 'r')) { $v = Get-NexField $it $k; if ($null -ne $v) { $y[$k] = [string]$v } }
            # 1.6: Antworten, Wuerfe und Notizen (ab NexLoot 0.25.1) - fuer die Webapp
            $am = ConvertTo-NexMap (Get-NexField $it 'a')
            if ($am.Count -gt 0) {
                $ao = New-Object System.Collections.Specialized.OrderedDictionary
                foreach ($n in (Get-NexSortedKeys $am)) { if ([string]$am[$n] -cmatch '^[A-Z]{1,6}$') { $ao[[string]$n] = [string]$am[$n] } }
                if ($ao.Count -gt 0) { $y['a'] = $ao }
            }
            $rm2 = ConvertTo-NexMap (Get-NexField $it 'ro')
            if ($rm2.Count -gt 0) {
                $roo = New-Object System.Collections.Specialized.OrderedDictionary
                foreach ($n in (Get-NexSortedKeys $rm2)) {
                    $pair = ConvertTo-NexList $rm2[$n]
                    if ($pair.Count -ge 1) { $roo[[string]$n] = [System.Collections.ArrayList]@((Get-NexLong $pair[0]), (Get-NexLong $(if ($pair.Count -ge 2) { $pair[1] } else { 0 }))) }
                }
                if ($roo.Count -gt 0) { $y['ro'] = $roo }
            }
            $ntm = ConvertTo-NexMap (Get-NexField $it 'nt')
            if ($ntm.Count -gt 0) {
                $nto = New-Object System.Collections.Specialized.OrderedDictionary
                foreach ($n in (Get-NexSortedKeys $ntm)) { if ($ntm[$n] -is [string] -and $ntm[$n] -ne '') { $nto[[string]$n] = [string]$ntm[$n] } }
                if ($nto.Count -gt 0) { $y['nt'] = $nto }
            }
            [void]$items.Add($y)
            # 1.13: Stimmen des Loot Council (NexLoot 0.50) - nicht in nexloot_state (oeffentlich lesbar), eigene Tabelle
            $vm = ConvertTo-NexMap (Get-NexField $it 'v')
            if ($vm.Count -gt 0) {
                $vo = New-Object System.Collections.Specialized.OrderedDictionary
                foreach ($n in (Get-NexSortedKeys $vm)) { if ([string]$n -ne '' -and $vm[$n] -is [string] -and $vm[$n] -ne '') { $vo[[string]$n] = [string]$vm[$n] } }
                if ($vo.Count -gt 0) {
                    $vi = [ordered]@{ id = (Get-NexLong (Get-NexField $it 'id')); w = [string](Get-NexField $it 'w'); v = $vo }
                    [void]$sessVotes.Add($vi)
                }
            }
        }
        $x['items'] = $items
        if ($sessVotes.Count -gt 0 -and $x.Contains('sid') -and $x.Contains('host')) {
            [void]$votes.Add([ordered]@{ host = $x['host']; sid = $x['sid']; items = $sessVotes })
        }
        # Teilnehmer (ab NexLoot 0.21, nur beim Offizier, der dabei war): im Spiel { Name = true }, in der Webapp eine Liste
        $mem = Get-NexNames (Get-NexField $e 'members')
        if ($mem.Count -gt 0) { $x['members'] = $mem }
        # 1.13: Ersatzbank laut Raid-Setup (NexLoot 0.50) - zaehlt fuer die Anwesenheit als dabei (wer in der Gruppe war, nur in members)
        $bn = New-Object System.Collections.ArrayList
        foreach ($n in (Get-NexNames (Get-NexField $e 'bench'))) { if (-not $mem.Contains($n)) { [void]$bn.Add($n) } }
        if ($bn.Count -gt 0) { $x['bench'] = $bn }
        # 1.13: Anwesenheit von Hand geaendert (NexLoot 0.50): { Name = { v (1 dabei, 2 Bank, 0 nicht dabei, -1 wie aufgezeichnet), at, by } }
        $fm = ConvertTo-NexMap (Get-NexField $e 'fix')
        if ($fm.Count -gt 0) {
            $fo = New-Object System.Collections.Specialized.OrderedDictionary
            foreach ($n in (Get-NexSortedKeys $fm)) {
                $f = $fm[$n]
                if (-not ($f -is [System.Collections.IDictionary]) -or ([string]$n).Length -lt 2) { continue }
                $fv = Get-NexField $f 'v'; $fa = Get-NexField $f 'at'
                if (-not (Test-NexNumber $fv) -or -not (Test-NexNumber $fa) -or [double]$fa -le 0) { continue }
                $vi = [long][math]::Floor([double]$fv)
                if ($vi -lt -1 -or $vi -gt 2) { continue }
                $o = [ordered]@{ v = $vi; at = [long][math]::Floor([double]$fa) }
                $fb = Get-NexField $f 'by'; if ($fb -is [string] -and $fb -ne '') { $o['by'] = $fb }
                $fo[[string]$n] = $o
            }
            if ($fo.Count -gt 0) { $x['fix'] = $fo }
        }
        $v = Get-NexField $e 'dp'; if ($null -ne $v -and (Get-NexLong $v) -gt 0) { $x['dp'] = Get-NexLong $v } # nach Discord gepostet (Companion 1.3)
        $v = Get-NexField $e 'dps' # was gepostet wurde (Historie-Schluessel, Companion 1.5: fuer Korrekturen)
        if ($null -ne $v) {
            $dl = New-Object System.Collections.ArrayList
            foreach ($q in (ConvertTo-NexList $v)) { if ($q -is [string] -and $q -ne '') { [void]$dl.Add($q) } }
            $x['dps'] = $dl
        }
        if ($x.Contains('sid') -and $x.Contains('host')) { [void]$sess.Add($x) }
    }
    $st['sessions'] = $sess
    $st['_votes'] = $votes # 1.13 (nur fuer nexloot_votes)
    $st['joined'] = ConvertTo-NexJoined (Get-NexField $db 'joined') # 1.13: Beitritt zur Gilde (NexLoot 0.50) - Anwesenheit ab da
    $st['moved'] = ConvertTo-NexMoved (Get-NexField $db 'moved') # 1.13: Reroll - alter Charakter zaehlt fuer den neuen
    $pr = Get-NexField $db 'prio' # 1.13: Prio-Listen (NexLoot 0.50) - nur fuer nexloot_prio, nie in nexloot_state
    if ($pr -is [System.Collections.IDictionary]) { $st['_prio'] = $pr }
    # Wipe-Marker (ab NexLoot 0.20): wer wann was geloescht hat - geloeschte Sessions nicht wieder einspielen
    $wipes = New-Object System.Collections.ArrayList
    foreach ($m in (ConvertTo-NexList (Get-NexField $db 'wipes'))) {
        if (-not ($m -is [System.Collections.IDictionary])) { continue }
        $x = New-Object System.Collections.Specialized.OrderedDictionary
        foreach ($k in @('at', 'from', 'to')) { $x[$k] = Get-NexLong (Get-NexField $m $k) }
        foreach ($k in @('what', 'r', 'by')) { $v = Get-NexField $m $k; if ($null -ne $v) { $x[$k] = [string]$v } }
        if ($x['at'] -gt 0) { [void]$wipes.Add($x) }
    }
    $st['wipes'] = $wipes
    $p = Get-NexField $db 'perm'
    if ($p -is [System.Collections.IDictionary] -and $null -ne (Get-NexField $p 'rev')) {
        $perm = New-Object System.Collections.Specialized.OrderedDictionary
        $perm['rev'] = Get-NexLong (Get-NexField $p 'rev')
        $perm['by'] = [string](Get-NexField $p 'by')
        $perm['at'] = Get-NexLong (Get-NexField $p 'at')
        $v = Get-NexField $p 'v'; if ($null -ne $v) { $perm['v'] = Get-NexLong $v }
        $r = New-Object System.Collections.ArrayList
        $rm = ConvertTo-NexMap (Get-NexField $p 'r')
        for ($i = 1; $i -le 9; $i++) { $f = ''; if ($rm.Contains([string]$i)) { $f = [string]$rm[[string]$i] }; [void]$r.Add($f) }
        $perm['r'] = $r
        # 1.6.1: einzelne Spieler (NexLoot 0.26): u = { Name = Rechte }, zusaetzlich zum Rang
        $um = ConvertTo-NexMap (Get-NexField $p 'u')
        if ($um.Count -gt 0) {
            $uo = New-Object System.Collections.Specialized.OrderedDictionary
            foreach ($n in (Get-NexSortedKeys $um)) { if ([string]$n -ne '' -and [string]$um[$n] -cmatch '^[A-Z]{1,12}$') { $uo[[string]$n] = [string]$um[$n] } }
            if ($uo.Count -gt 0) { $perm['u'] = $uo }
        }
        $st['perm'] = $perm
    } else { $st['perm'] = $null }
    $items = New-Object System.Collections.Specialized.OrderedDictionary
    $im = ConvertTo-NexMap (Get-NexField $db 'items')
    foreach ($k in $im.Keys) {
        $it = $im[$k]
        if ($k -eq '_decay' -and $it -is [System.Collections.IDictionary]) {
            # 1.6: Merker "Verfall bei Discord gepostet" (steht bei den Item-Namen, damit es keine neue Datenbank-Funktion braucht)
            $y = New-Object System.Collections.Specialized.OrderedDictionary
            $y['dp'] = Get-NexLong (Get-NexField $it 'dp')
            $v = Get-NexField $it 'by'; if ($null -ne $v) { $y['by'] = [string]$v }
            # wer gerade postet (reserviert): c = Name, ct = seit wann, v = welcher Verfall
            $v = Get-NexField $it 'c'; if ($null -ne $v -and [string]$v -ne '') { $y['c'] = [string]$v; $y['ct'] = Get-NexLong (Get-NexField $it 'ct'); $y['v'] = Get-NexLong (Get-NexField $it 'v') }
            $items[$k] = $y
        } elseif ($it -is [System.Collections.IDictionary]) {
            $y = New-Object System.Collections.Specialized.OrderedDictionary
            $v = Get-NexField $it 'n'; if ($null -ne $v) { $y['n'] = [string]$v }
            $v = Get-NexField $it 'q'; if ($null -ne $v) { $y['q'] = Get-NexLong $v }
            $items[$k] = $y
        }
    }
    $st['items'] = $items
    $classes = New-Object System.Collections.Specialized.OrderedDictionary
    $cm = ConvertTo-NexMap (Get-NexField $db 'classes')
    foreach ($k in $cm.Keys) { if ($cm[$k] -is [string]) { $classes[$k] = $cm[$k] } }
    $st['classes'] = $classes
    # Namen und Farben der Auswahl-Knoepfe (ab NexLoot 0.25): { rev, at, by, l = { KEY = Name }, c = { KEY = rrggbb } }
    $st['choices'] = $null
    $ch = Get-NexField $db 'choices'
    if ($ch -is [System.Collections.IDictionary] -and $null -ne (Get-NexField $ch 'rev')) {
        $co = New-Object System.Collections.Specialized.OrderedDictionary
        $co['rev'] = Get-NexLong (Get-NexField $ch 'rev')
        $co['at'] = Get-NexLong (Get-NexField $ch 'at')
        $co['by'] = [string](Get-NexField $ch 'by')
        $lo = New-Object System.Collections.Specialized.OrderedDictionary
        $lm = ConvertTo-NexMap (Get-NexField $ch 'l')
        foreach ($k in (Get-NexSortedKeys $lm)) { if ([string]$k -match '^[A-Z]+$' -and $lm[$k] -is [string] -and $lm[$k] -ne '') { $lo[[string]$k] = [string]$lm[$k] } }
        $cc = New-Object System.Collections.Specialized.OrderedDictionary
        $cm = ConvertTo-NexMap (Get-NexField $ch 'c')
        foreach ($k in (Get-NexSortedKeys $cm)) { if ([string]$k -match '^[A-Z]+$' -and [string]$cm[$k] -match '^[0-9a-fA-F]{6}$') { $cc[[string]$k] = ([string]$cm[$k]).ToLowerInvariant() } }
        $co['l'] = $lo
        $co['c'] = $cc
        $st['choices'] = $co
    }
    # 1.7: Gildenlisten und Spieler-Infos (NexLoot 0.29, nur Offiziere) - nur fuer die Gildenuebersicht, nie in nexloot_state
    $rs = Get-NexField $db 'rosters'
    if ($rs -is [System.Collections.IDictionary]) { $st['_rosters'] = $rs }
    $mi = Get-NexField $db 'minfo'
    if ($mi -is [System.Collections.IDictionary]) { $st['_minfo'] = $mi }
    # 1.9: Rezepte (NexLoot 0.31, nur Offiziere) - nur fuer die Webapp (nexloot_recipes), nie in nexloot_state
    $rc = Get-NexField $db 'recipes'
    if ($rc -is [System.Collections.IDictionary]) { $st['_recipes'] = $rc }
    $rn = Get-NexField $db 'rnames'
    if ($rn -is [System.Collections.IDictionary]) { $st['_rnames'] = $rn }
    $rl = Get-NexField $db 'rnLang'
    if ($rl -is [string] -and $rl -cmatch '^[a-z]{2}[A-Z]{2}$') { $st['_rnLang'] = $rl }
    # 1.10: Ausruestung (NexLoot 0.35, nur Offiziere) - nur fuer die Webapp (nexloot_gear), nie in nexloot_state
    $gr = Get-NexField $db 'gear'
    if ($gr -is [System.Collections.IDictionary]) { $st['_gear'] = $gr }
    $en = Get-NexField $db 'enames'
    if ($en -is [System.Collections.IDictionary]) { $st['_enames'] = $en }
    return $st
}

function Get-NexHistKey($h) {
    return ('{0}|{1}|{2}|{3}|{4}' -f $h['t'], $h['name'], $h['id'], $h['cost'], $h['key'])
}

function Get-NexHistSet($st) {
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    if ($null -ne $st) { foreach ($h in $st['history']) { [void]$set.Add((Get-NexHistKey $h)) } }
    return , $set
}

# Inhalt, der ueber die Stand-Nummer abgeglichen wird: Coins, Historie, Verfall
function Get-NexCoreJson($st) {
    $keys = New-Object 'System.Collections.Generic.List[string]'
    foreach ($h in $st['history']) { $keys.Add((Get-NexHistKey $h)) }
    $keys.Sort([StringComparer]::Ordinal)
    $core = New-Object System.Collections.Specialized.OrderedDictionary
    $core['coins'] = $st['coins']
    $core['history'] = $keys
    $core['lastDecay'] = $st['lastDecay']
    return ConvertTo-NexJson $core
}
function Get-NexCoreHash($st) { return Get-NexSha256 (Get-NexCoreJson $st) }

# Basis fuer den naechsten Abgleich: was Spiel und Webapp zuletzt gemeinsam hatten
function Get-NexBase($st) {
    $b = New-Object System.Collections.Specialized.OrderedDictionary
    $b['rev'] = $st['rev']
    $b['hash'] = Get-NexCoreHash $st
    $keys = New-Object System.Collections.ArrayList
    foreach ($h in $st['history']) { [void]$keys.Add((Get-NexHistKey $h)) }
    $b['hist'] = $keys
    $b['coins'] = $st['coins']
    $b['lastDecay'] = $st['lastDecay']
    return $b
}

# ---------------------------------------------------------------------------------------------
# Zusammenfuehren von Sessions, Rechten, Item-Namen, Klassen (die laufen nicht ueber die Stand-Nummer)
# ---------------------------------------------------------------------------------------------
function Merge-NexSessions($a, $b) {
    $byKey = New-Object System.Collections.Specialized.OrderedDictionary
    foreach ($src in @($b, $a)) {
        if ($null -eq $src) { continue }
        foreach ($e in $src) {
            $k = [string]$e['host'] + '|' + [string]$e['sid']
            if (-not $byKey.Contains($k)) { $byKey[$k] = $e; continue }
            $o = $byKey[$k]
            $n = New-Object System.Collections.Specialized.OrderedDictionary
            $newer = $e
            $older = $o
            if ((Get-NexLong $o['at']) -gt (Get-NexLong $e['at'])) { $newer = $o; $older = $e }
            foreach ($f in @('sid', 'host', 'start', 'stop', 'name', 'at')) {
                if ($newer.Contains($f)) { $n[$f] = $newer[$f] } elseif ($older.Contains($f) -and $f -ne 'stop') { $n[$f] = $older[$f] }
            }
            if ($o.Contains('start') -and $e.Contains('start')) { $n['start'] = [math]::Min((Get-NexLong $o['start']), (Get-NexLong $e['start'])) }
            $ia = $o['items']; $ib = $e['items']
            $ca = 0; if ($null -ne $ia) { $ca = @($ia | Where-Object { $_ -and $_.Contains('w') }).Count }
            $cb = 0; if ($null -ne $ib) { $cb = @($ib | Where-Object { $_ -and $_.Contains('w') }).Count }
            # mehr Gewinner gewinnt; bei Gleichstand die laengere Liste, sonst der neuere Stand (1.6: Korrekturen im Rueckblick)
            $useB = ($cb -gt $ca -or ($cb -eq $ca -and @($ib).Count -gt @($ia).Count) -or ($cb -eq $ca -and @($ib).Count -eq @($ia).Count -and [object]::ReferenceEquals($newer, $e) -and (Get-NexLong $e['at']) -gt (Get-NexLong $o['at'])))
            if ($useB) { $n['items'] = $ib; $other = $ia } else { $n['items'] = $ia; $other = $ib }
            # 1.6: Antworten/Wuerfe vom anderen Stand ergaenzen (gleiche Stelle, gleiches Item)
            if ($null -ne $n['items'] -and $null -ne $other) {
                $ol = @($other)
                $i2 = 0
                foreach ($x2 in @($n['items'])) {
                    if ($i2 -lt $ol.Count -and $x2 -is [System.Collections.IDictionary] -and $ol[$i2] -is [System.Collections.IDictionary] -and
                        -not $x2.Contains('a') -and $ol[$i2].Contains('a') -and (Get-NexLong $x2['id']) -eq (Get-NexLong $ol[$i2]['id']) -and [string]$x2['w'] -eq [string]$ol[$i2]['w']) {
                        foreach ($f2 in @('a', 'ro', 'nt')) { if ($ol[$i2].Contains($f2)) { $x2[$f2] = $ol[$i2][$f2] } }
                    }
                    $i2++
                }
            }
            # Teilnehmer aus beiden zusammen, "nach Discord gepostet" bleibt erhalten
            $all = New-Object System.Collections.ArrayList
            foreach ($src2 in @($o['members'], $e['members'])) { if ($null -ne $src2) { foreach ($x in $src2) { [void]$all.Add($x) } } }
            $mem = Get-NexNames $all
            if ($mem.Count -gt 0) { $n['members'] = $mem }
            # 1.13: Ersatzbank aus beiden zusammen (ohne wer in der Gruppe war)
            $ball = New-Object System.Collections.ArrayList
            foreach ($src2 in @($o['bench'], $e['bench'])) { if ($null -ne $src2) { foreach ($x in $src2) { if (-not $mem.Contains($x)) { [void]$ball.Add($x) } } } }
            $bn = Get-NexNames $ball
            if ($bn.Count -gt 0) { $n['bench'] = $bn }
            # 1.13: Aenderungen von Hand aus beiden (je Name die neuere)
            $fx = New-Object System.Collections.Specialized.OrderedDictionary
            foreach ($src2 in @($o['fix'], $e['fix'])) {
                if (-not ($src2 -is [System.Collections.IDictionary])) { continue }
                foreach ($nn in $src2.Keys) {
                    $c = $src2[$nn]
                    if (-not $fx.Contains($nn)) { $fx[$nn] = $c; continue }
                    $p = $fx[$nn]
                    $ca = Get-NexLong $c['at']; $pa = Get-NexLong $p['at']
                    if ($ca -gt $pa -or ($ca -eq $pa -and (Get-NexLong $c['v']) -gt (Get-NexLong $p['v']))) { $fx[$nn] = $c }
                }
            }
            if ($fx.Count -gt 0) {
                $fs = New-Object System.Collections.Specialized.OrderedDictionary
                foreach ($kk in (Get-NexSortedKeys $fx)) { $fs[$kk] = $fx[$kk] }
                $n['fix'] = $fs
            }
            $dp = [math]::Max((Get-NexLong $o['dp']), (Get-NexLong $e['dp']))
            if ($dp -gt 0) { $n['dp'] = $dp }
            # 1.5: was gepostet wurde - vom Eintrag mit dem neueren Merker
            $dps = $null
            if ((Get-NexLong $o['dp']) -ge (Get-NexLong $e['dp'])) { $dps = $o['dps']; if ($null -eq $dps) { $dps = $e['dps'] } }
            else { $dps = $e['dps']; if ($null -eq $dps) { $dps = $o['dps'] } }
            if ($null -ne $dps) { $n['dps'] = $dps }
            $byKey[$k] = $n
        }
    }
    $list = New-Object System.Collections.ArrayList
    foreach ($k in $byKey.Keys) { [void]$list.Add($byKey[$k]) }
    $sorted = New-Object System.Collections.ArrayList
    foreach ($e in ($list | Sort-Object { $s = Get-NexLong $_['start']; if ($s -eq 0) { $s = Get-NexLong $_['sid'] }; $s })) { [void]$sorted.Add($e) }
    while ($sorted.Count -gt 300) { $sorted.RemoveAt(0) }
    return , $sorted
}

function Merge-NexWipes($a, $b) {
    $byKey = New-Object System.Collections.Specialized.OrderedDictionary
    foreach ($src in @($a, $b)) {
        if ($null -eq $src) { continue }
        foreach ($m in $src) {
            $k = '{0}|{1}|{2}|{3}' -f $m['at'], $m['from'], $m['to'], $m['what']
            if (-not $byKey.Contains($k)) { $byKey[$k] = $m }
        }
    }
    $list = New-Object System.Collections.ArrayList
    foreach ($m in ($byKey.Values | Sort-Object { Get-NexLong $_['at'] })) { [void]$list.Add($m) }
    while ($list.Count -gt 20) { $list.RemoveAt(0) }
    return , $list
}

# Session von einem Wipe erfasst? (Start im Bereich, seit dem Wipe nicht mehr geaendert - wie im Addon)
function Test-NexSessWiped($e, $wipes) {
    $st = Get-NexLong $e['start']
    if ($st -le 0) { $st = Get-NexLong $e['sid'] }
    $at = $st
    if ($e.Contains('at')) { $at = Get-NexLong $e['at'] }
    foreach ($m in $wipes) {
        if (([string]$m['what']).Contains('S') -and $st -ge (Get-NexLong $m['from']) -and $st -le (Get-NexLong $m['to']) -and $at -le (Get-NexLong $m['at'])) { return $true }
    }
    return $false
}
function Select-NexSessions($sess, $wipes) {
    $out = New-Object System.Collections.ArrayList
    foreach ($e in $sess) { if (-not (Test-NexSessWiped $e $wipes)) { [void]$out.Add($e) } }
    return , $out
}

function Merge-NexMaps($a, $b) {
    # a hat Vorrang
    $m = New-Object System.Collections.Specialized.OrderedDictionary
    if ($null -ne $b) { foreach ($k in $b.Keys) { $m[$k] = $b[$k] } }
    if ($null -ne $a) { foreach ($k in $a.Keys) { $m[$k] = $a[$k] } }
    return $m
}

function Merge-NexPerm($a, $b) {
    if ($null -eq $a) { return $b }
    if ($null -eq $b) { return $a }
    if ((Get-NexLong $b['rev']) -gt (Get-NexLong $a['rev'])) { return $b }
    return $a
}

# Neuer Stand: Kern (Coins/Historie/Verfall) von $core, Rest aus beiden zusammengefuehrt
function New-NexTarget($core, [long] $rev, $L, $W) {
    $t = New-Object System.Collections.Specialized.OrderedDictionary
    $t['rev'] = $rev
    $t['coins'] = $core['coins']
    $t['history'] = $core['history']
    $t['lastDecay'] = $core['lastDecay']
    $sl = $null; $sw = $null; $pl = $null; $pw = $null; $il = $null; $iw = $null; $cl = $null; $cw = $null; $wl = $null; $ww = $null
    if ($null -ne $L) { $sl = $L['sessions']; $pl = $L['perm']; $il = $L['items']; $cl = $L['classes']; $wl = $L['wipes'] }
    if ($null -ne $W) { $sw = $W['sessions']; $pw = $W['perm']; $iw = $W['items']; $cw = $W['classes']; $ww = $W['wipes'] }
    $t['wipes'] = Merge-NexWipes $wl $ww
    $t['sessions'] = Select-NexSessions (Merge-NexSessions $sl $sw) $t['wipes']
    $t['perm'] = Merge-NexPerm $pl $pw
    $t['items'] = Merge-NexMaps $il $iw
    # 1.6: Merker "Verfall gepostet" kommt nur aus der Webapp (nie aus dem Spiel)
    if ($t['items'].Contains('_decay')) { $t['items'].Remove('_decay') }
    if ($null -ne $iw -and $iw.Contains('_decay')) { $t['items']['_decay'] = $iw['_decay'] }
    $t['classes'] = Merge-NexMaps $cl $cw
    $chl = $null; $chw = $null
    if ($null -ne $L) { $chl = $L['choices'] }
    if ($null -ne $W) { $chw = $W['choices'] }
    $t['choices'] = Merge-NexPerm $chl $chw # (neuerer Stand gewinnt, wie bei den Rechten)
    $jl = $null; $jw = $null
    if ($null -ne $L) { $jl = $L['joined'] }
    if ($null -ne $W) { $jw = $W['joined'] }
    $t['joined'] = Merge-NexJoined $jl $jw # 1.13: Beitritte (frueherer gewinnt)
    $ml = $null; $mw = $null
    if ($null -ne $L) { $ml = $L['moved'] }
    if ($null -ne $W) { $mw = $W['moved'] }
    $t['moved'] = Merge-NexMoved $ml $mw # 1.13: Rerolls (neuerer gewinnt)
    return $t
}

# ---------------------------------------------------------------------------------------------
# Verfall aus der Datenbank (ab 1.4): die Datenbank zieht jeden Mittwoch 5:30 die Prozente ab und traegt
# "Verfall" (Name *, Grund "-10%" bzw. "-10% (3 Wochen)") in die Historie ein.
# ---------------------------------------------------------------------------------------------
function Get-NexDecayInfo([string] $Why) {
    if ($Why -match '^-(\d+)%(?: \((\d+) Wochen\))?$') {
        $wk = 1
        if ($Matches[2]) { $wk = [int]$Matches[2] }
        return , @([int]$Matches[1], $wk)
    }
    return $null
}

# Coins nach dem Verfall (abgerundet, Minus und 0 bleiben)
function Get-NexDecayed($Coins, [int] $Pct, [int] $Weeks) {
    $res = New-Object System.Collections.Specialized.OrderedDictionary
    $src = ConvertTo-NexMap $Coins
    foreach ($k in $src.Keys) {
        $val = Get-NexLong $src[$k]
        if ($val -gt 0) { for ($i = 0; $i -lt $Weeks; $i++) { $val = [long][math]::Floor(($val * (100 - $Pct)) / 100) } }
        $res[$k] = $val
    }
    return $res
}

# Eintraege zeitlich passend in die Historie einsortieren
function Add-NexHistByTime($Hist, $Extra) {
    $res = New-Object System.Collections.ArrayList
    $queue = New-Object System.Collections.ArrayList
    foreach ($x in ($Extra | Sort-Object { Get-NexLong $_['t'] })) { [void]$queue.Add($x) }
    foreach ($h in $Hist) {
        while ($queue.Count -gt 0 -and (Get-NexLong $queue[0]['t']) -lt (Get-NexLong $h['t'])) { [void]$res.Add($queue[0]); $queue.RemoveAt(0) }
        [void]$res.Add($h)
    }
    foreach ($x in $queue) { [void]$res.Add($x) }
    return , $res
}

# Hat die Webapp seit dem letzten Abgleich NUR den Verfall der Datenbank dazubekommen?
# Ja: Liste @{ Entry; Pct; Weeks } der neuen Verfall-Eintraege. Nein: $null
function Get-NexWebDecayOnly($W, $B, $AddedW, $RemovedW) {
    if ($null -eq $W -or $null -eq $B -or $null -eq $B['coins']) { return $null }
    if (@($RemovedW).Count -gt 0 -or @($AddedW).Count -eq 0) { return $null }
    $added = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($k in $AddedW) { [void]$added.Add([string]$k) }
    $found = New-Object System.Collections.ArrayList
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $expect = ConvertTo-NexMap $B['coins']
    foreach ($h in $W['history']) {
        $hk = Get-NexHistKey $h
        if (-not $added.Contains($hk) -or -not $seen.Add($hk)) { continue }
        if ([string]$h['key'] -ne 'V' -or [string]$h['name'] -ne '*') { return $null }
        $info = Get-NexDecayInfo ([string]$h['why'])
        if ($null -eq $info) { return $null }
        $expect = Get-NexDecayed $expect $info[0] $info[1]
        [void]$found.Add(@{ Entry = $h; Pct = $info[0]; Weeks = $info[1] })
    }
    if ($found.Count -ne $added.Count) { return $null }
    # Coins der Webapp muessen genau "Stand vom letzten Abgleich minus Verfall" sein
    $wc = ConvertTo-NexMap $W['coins']
    if ($wc.Count -ne $expect.Count) { return $null }
    foreach ($k in $expect.Keys) {
        if (-not $wc.Contains($k) -or (Get-NexLong $wc[$k]) -ne (Get-NexLong $expect[$k])) { return $null }
    }
    if ((Get-NexLong $W['lastDecay']) -le (Get-NexLong $B['lastDecay'])) { return $null }
    return , $found
}

# ---------------------------------------------------------------------------------------------
# Entscheidung: wer hat den neueren Stand?
#   L = Stand im Spiel (SavedVariables), W = Stand in der Webapp, B = gemeinsame Basis vom letzten Abgleich
# Ergebnis: Winner 'L' / 'W' / '' , Rev (neue Stand-Nummer), Push (in die Webapp), WebData (ins Addon schreiben),
#           Conflict + Lost (eigene Aenderungen, die der Webapp-Stand ueberschreibt)
# ---------------------------------------------------------------------------------------------
function Get-NexDecision($L, $W, $B) {
    $d = @{ Winner = ''; Rev = 0L; Push = $false; WebData = $false; Conflict = $false; Reason = ''; LostHist = @(); LostCoins = @()
        Core = $null; Decay = $false }
    if ($null -eq $L -and $null -eq $W) { $d.Reason = 'keine Daten'; return $d }
    if ($null -eq $W) { $d.Winner = 'L'; $d.Rev = [math]::Max(1L, [long]$L['rev']); $d.Push = $true; $d.Reason = 'erster Upload'; return $d }
    if ($null -eq $L) { $d.Winner = 'W'; $d.Rev = [long]$W['rev']; $d.WebData = $true; $d.Reason = 'noch keine Daten im Spiel'; return $d }
    $lr = [long]$L['rev']; $wr = [long]$W['rev']
    if ((Get-NexCoreHash $L) -eq (Get-NexCoreHash $W)) {
        if ($lr -gt $wr) { $d.Winner = 'L'; $d.Rev = $lr; $d.Push = $true; $d.Reason = 'gleicher Inhalt, neuere Stand-Nummer im Spiel' }
        elseif ($wr -gt $lr) { $d.Winner = 'W'; $d.Rev = $wr; $d.WebData = $true; $d.Reason = 'gleicher Inhalt, neuere Stand-Nummer in der Webapp' }
        else { $d.Winner = ''; $d.Rev = $lr; $d.Reason = 'gleich' }
        return $d
    }
    $Ls = Get-NexHistSet $L; $Ws = Get-NexHistSet $W
    $Bs = New-Object 'System.Collections.Generic.HashSet[string]'
    if ($null -ne $B) { foreach ($k in $B['hist']) { [void]$Bs.Add([string]$k) } }
    $addedL = @(); $addedW = @(); $removedL = @(); $removedW = @()
    foreach ($k in $Ls) { if (-not $Bs.Contains($k)) { $addedL += $k } }
    foreach ($k in $Ws) { if (-not $Bs.Contains($k)) { $addedW += $k } }
    foreach ($k in $Bs) { if (-not $Ls.Contains($k)) { $removedL += $k }; if (-not $Ws.Contains($k)) { $removedW += $k } }
    $LcW = ([long]$L['lastDecay'] -ge [long]$W['lastDecay'])
    foreach ($k in $addedW) { if (-not $Ls.Contains($k)) { $LcW = $false; break } }
    foreach ($k in $removedW) { if ($Ls.Contains($k)) { $LcW = $false; break } }
    $WcL = ([long]$W['lastDecay'] -ge [long]$L['lastDecay'])
    foreach ($k in $addedL) { if (-not $Ws.Contains($k)) { $WcL = $false; break } }
    foreach ($k in $removedL) { if ($Ws.Contains($k)) { $WcL = $false; break } }
    $win = ''
    if ($LcW -and -not $WcL) { $win = 'L'; $d.Reason = 'Spiel hat alles aus der Webapp und mehr' }
    elseif ($WcL -and -not $LcW) { $win = 'W'; $d.Reason = 'Webapp hat alles aus dem Spiel und mehr' }
    elseif ($LcW -and $WcL) {
        if ($lr -gt $wr) { $win = 'L'; $d.Reason = 'nur Coins geaendert, Spiel neuer' }
        elseif ($wr -gt $lr) { $win = 'W'; $d.Reason = 'nur Coins geaendert, Webapp neuer' }
    }
    if ($win -eq 'L') {
        $d.Winner = 'L'; $d.Push = $true
        if ($lr -gt $wr) { $d.Rev = $lr } else { $d.Rev = $wr + 1; $d.WebData = $true }
        return $d
    }
    if ($win -eq 'W') {
        $d.Winner = 'W'; $d.WebData = $true
        if ($wr -gt $lr) { $d.Rev = $wr } else { $d.Rev = $lr + 1; $d.Push = $true }
        return $d
    }
    # 1.4: In der Webapp ist seit dem letzten Abgleich nur der Verfall der Datenbank dazugekommen, im Spiel
    # aber eigene Eintraege (z. B. Raid noch nicht hochgeladen). Dann kein Konflikt: der Verfall wird auf den
    # Stand im Spiel angewendet, nichts geht verloren.
    $dec = Get-NexWebDecayOnly $W $B $addedW $removedW
    if ($null -ne $dec) {
        $ownDecay = $false
        foreach ($h in $L['history']) { if ([string]$h['key'] -eq 'V' -and -not $Bs.Contains((Get-NexHistKey $h))) { $ownDecay = $true; break } }
        $core = New-Object System.Collections.Specialized.OrderedDictionary
        if ($ownDecay) {
            # Das Spiel hat den Verfall schon selbst gemacht (altes Addon): nicht doppelt abziehen
            $core['coins'] = $L['coins']
            $core['history'] = $L['history']
            $d.Reason = 'Verfall schon im Spiel gemacht - Verfall der Datenbank nicht doppelt'
        } else {
            $nc = $L['coins']
            $extra = New-Object System.Collections.ArrayList
            foreach ($x in $dec) { $nc = Get-NexDecayed $nc $x.Pct $x.Weeks; [void]$extra.Add($x.Entry) }
            $core['coins'] = $nc
            $core['history'] = Add-NexHistByTime $L['history'] $extra
            $d.Decay = $true
            $d.Reason = 'Verfall aus der Datenbank auf den Stand im Spiel angewendet'
        }
        $core['lastDecay'] = [math]::Max([long]$L['lastDecay'], [long]$W['lastDecay'])
        $d.Core = $core; $d.Winner = 'L'; $d.Push = $true; $d.WebData = $true
        $d.Rev = [math]::Max($lr, $wr) + 1
        return $d
    }
    # Konflikt: beide Seiten haben unabhaengig voneinander geaendert. Der Webapp-Stand gilt fuer alle,
    # die eigenen Aenderungen werden im Bericht aufgelistet.
    $d.Conflict = $true; $d.Winner = 'W'; $d.Push = $true; $d.WebData = $true
    $d.Rev = [math]::Max($lr, $wr) + 1
    $d.Reason = 'Konflikt'
    $lost = @()
    foreach ($h in $L['history']) { $k = Get-NexHistKey $h; if (-not $Ws.Contains($k) -and -not $Bs.Contains($k)) { $lost += , $h } }
    $d.LostHist = $lost
    $lc = @()
    foreach ($n in (Get-NexSortedKeys $L['coins'])) {
        $lv = [long]$L['coins'][$n]; $wv = $null
        if ($W['coins'].Contains($n)) { $wv = [long]$W['coins'][$n] }
        if ($null -eq $wv -or $lv -ne $wv) { $lc += , @($n, $lv, $wv) }
    }
    $d.LostCoins = $lc
    return $d
}

# ---------------------------------------------------------------------------------------------
# Supabase (REST)
# ---------------------------------------------------------------------------------------------
function Get-NexHeaders($cfg) {
    $h = @{ apikey = $cfg.key; Accept = 'application/json' }
    if ($cfg.key -like 'eyJ*') { $h['Authorization'] = 'Bearer ' + $cfg.key }
    return $h
}

function Get-NexErrorText($err) {
    $msg = ''
    try { if ($err.ErrorDetails -and $err.ErrorDetails.Message) { $msg = $err.ErrorDetails.Message } } catch { }
    if (-not $msg) { $msg = $err.Exception.Message }
    try { $j = ConvertFrom-NexJson $msg; if ($j -is [System.Collections.IDictionary] -and $j.Contains('message')) { $msg = [string]$j['message'] } } catch { }
    return $msg
}

function Invoke-NexHttp($cfg, [string] $Method, [string] $Path, $BodyObj) {
    $url = $cfg.url.TrimEnd('/') + $Path
    $params = @{ Uri = $url; Method = $Method; Headers = (Get-NexHeaders $cfg); TimeoutSec = 25; UseBasicParsing = $true }
    if ($null -ne $BodyObj) {
        $params['Body'] = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-NexJson $BodyObj))
        $params['ContentType'] = 'application/json; charset=utf-8'
    }
    try {
        $resp = Invoke-WebRequest @params
    } catch {
        throw (Get-NexErrorText $_)
    }
    $content = [System.Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray())
    return ConvertFrom-NexJson $content
}

function Get-NexWeb($cfg) {
    $g = [uri]::EscapeDataString($cfg.guild)
    $rows = Invoke-NexHttp $cfg 'GET' "/rest/v1/nexloot_state?guild=eq.$g&select=rev,data,updated_at,updated_by" $null
    if ($null -eq $rows -or $rows.Count -eq 0) { return $null }
    $row = $rows[0]
    $st = ConvertTo-NexState $row['data'] (Get-NexLong $row['rev'])
    if ($null -ne $st) { $st['_updated_at'] = $row['updated_at']; $st['_updated_by'] = $row['updated_by'] }
    return $st
}

function Push-NexWeb($cfg, $target) {
    $data = New-Object System.Collections.Specialized.OrderedDictionary
    foreach ($k in $target.Keys) { if (-not ([string]$k).StartsWith('_')) { $data[$k] = $target[$k] } }
    $body = [ordered]@{ p_guild = $cfg.guild; p_rev = [long]$target['rev']; p_data = $data; p_by = $cfg.name; p_secret = $cfg.password }
    return Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_push' $body
}

function Push-NexExtras($cfg, $items, $classes, $sessions) {
    $body = [ordered]@{ p_guild = $cfg.guild; p_items = $items; p_classes = $classes; p_sessions = $sessions; p_secret = $cfg.password }
    return Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_extras' $body
}

# ---------------------------------------------------------------------------------------------
# Dateien
# ---------------------------------------------------------------------------------------------
$script:NexUtf8 = New-Object System.Text.UTF8Encoding($false)

function Read-NexSV([string] $Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    $text = [System.IO.File]::ReadAllText($Path, $script:NexUtf8)
    $db = ConvertFrom-NexLua $text 'NexLootDB'
    if ($null -eq $db) { return $null }
    return ConvertTo-NexState $db
}

function Write-NexFileAtomic([string] $Path, [string] $Text) {
    $tmp = $Path + '.tmp'
    [System.IO.File]::WriteAllText($tmp, $Text, $script:NexUtf8)
    if (Test-Path -LiteralPath $Path) { [System.IO.File]::Copy($tmp, $Path, $true); [System.IO.File]::Delete($tmp) }
    else { [System.IO.File]::Move($tmp, $Path) }
}

# WebData.lua: das liest das Addon beim Laden (nach Login oder /reload)
function Write-NexWebData([string] $Path, $target, $baseRev, [long] $checkedAt, $setups = $null, $prio = $null) {
    $w = New-Object System.Collections.Specialized.OrderedDictionary
    foreach ($k in @('rev', 'coins', 'history', 'lastDecay', 'perm', 'wipes', 'choices')) { $w[$k] = $target[$k] }
    $sl = New-Object System.Collections.ArrayList # Sessions ohne Teilnehmer/Discord-Merker (braucht das Addon nicht)
    foreach ($e in $target['sessions']) {
        $x = New-Object System.Collections.Specialized.OrderedDictionary
        foreach ($k in $e.Keys) { if ($k -ne 'members' -and $k -ne 'bench' -and $k -ne 'fix' -and $k -ne 'dp' -and $k -ne 'dps') { $x[$k] = $e[$k] } }
        if ($null -ne $e['items']) {
            # 1.6: Antworten/Wuerfe/Notizen nur fuer die Webapp - das Addon hat sie selbst (haelt WebData.lua klein)
            $il2 = New-Object System.Collections.ArrayList
            foreach ($it in $e['items']) {
                if (-not ($it -is [System.Collections.IDictionary])) { [void]$il2.Add($it); continue }
                $y = New-Object System.Collections.Specialized.OrderedDictionary
                foreach ($k in $it.Keys) { if ($k -ne 'a' -and $k -ne 'ro' -and $k -ne 'nt') { $y[$k] = $it[$k] } }
                [void]$il2.Add($y)
            }
            $x['items'] = $il2
        }
        [void]$sl.Add($x)
    }
    $w['sessions'] = $sl
    if ($null -ne $baseRev) { $w['baseRev'] = [long]$baseRev }
    $w['checkedAt'] = $checkedAt
    if ($null -ne $setups) { $w['setups'] = $setups } # 1.8: veroeffentlichte Raid-Setups (NexLoot 0.30)
    if ($null -ne $prio -and $prio.Count -gt 0) { $w['prio'] = $prio } # 1.13: Prio-Listen, die in der Webapp neuer sind (NexLoot 0.50)
    $text = "-- NexLoot: Stand aus der Webapp. Geschrieben von der NexLoot-Companion-App am " +
        [DateTime]::Now.ToString('dd.MM.yyyy HH:mm:ss', $script:NexInv) + ".`n-- Nicht von Hand bearbeiten.`nNexLootWebData = " +
        (ConvertTo-NexLua $w) + "`n"
    Write-NexFileAtomic $Path $text
}

function Get-NexUnixNow() { return [long][math]::Floor(([DateTime]::UtcNow - [DateTime]'1970-01-01').TotalSeconds) }

# ---------------------------------------------------------------------------------------------
# 1.13: Loot Council (NexLoot 0.50) - Prio-Listen und Stimmen (Datenbank: nexloot_council.sql)
# ---------------------------------------------------------------------------------------------
# Prio-Listen einheitlich: { Name = { at, by, l = [IDs, hoechstens 10], h = [IDs] } }
# Spiel: h = { [ID] = true }, Webapp: h = [IDs]. "habe ich" nur fuer Items, die auf der Liste stehen.
function ConvertTo-NexPrioMap($raw) {
    $out = New-Object System.Collections.Specialized.OrderedDictionary
    $m = ConvertTo-NexMap $raw
    foreach ($n in (Get-NexSortedKeys $m)) {
        $x = $m[$n]
        if (-not ($x -is [System.Collections.IDictionary]) -or ([string]$n).Length -lt 2) { continue }
        $l = New-Object System.Collections.ArrayList
        foreach ($id in (ConvertTo-NexList (Get-NexField $x 'l'))) {
            if (-not (Test-NexNumber $id)) { continue }
            $v = [long][math]::Floor([double]$id)
            if ($v -gt 0 -and -not $l.Contains($v) -and $l.Count -lt 10) { [void]$l.Add($v) }
        }
        $hs = New-Object 'System.Collections.Generic.SortedSet[long]'
        $hv = Get-NexField $x 'h'
        if ($hv -is [System.Collections.IDictionary]) {
            foreach ($k in $hv.Keys) { $v = 0L; if ([long]::TryParse([string]$k, [ref]$v) -and $hv[$k] -eq $true) { [void]$hs.Add($v) } }
        } else {
            foreach ($id in (ConvertTo-NexList $hv)) { if (Test-NexNumber $id) { [void]$hs.Add([long][math]::Floor([double]$id)) } }
        }
        $h = New-Object System.Collections.ArrayList
        foreach ($v in $hs) { if ($l.Contains($v)) { [void]$h.Add($v) } }
        $o = New-Object System.Collections.Specialized.OrderedDictionary
        $o['at'] = Get-NexLong (Get-NexField $x 'at')
        $by = Get-NexField $x 'by'; if ($by -is [string] -and $by -ne '') { $o['by'] = $by } else { $o['by'] = [string]$n }
        $o['l'] = $l
        $o['h'] = $h
        $out[[string]$n] = $o
    }
    return , $out
}

# Abgleich: neuer im Spiel -> hochladen; neuer in der Webapp -> Rueckgabe (kommt in WebData.lua)
function Update-NexPrio($ctx, $L, [long] $Now) {
    $cfg = $ctx.cfg; $state = $ctx.state
    if ($state.Contains('prioOff') -and $Now -lt (Get-NexLong $state['prioOff'])) { return $null }
    $local = ConvertTo-NexPrioMap $L['_prio']
    $web = $null
    try {
        $web = ConvertTo-NexPrioMap (Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_prio_list' ([ordered]@{ p_guild = $cfg.guild }))
    } catch {
        $msg = [string]$_
        if (Test-NexMissingRpc $msg 'nexloot_prio_list') { $state['prioOff'] = $Now + 21600; return $null } # nexloot_council.sql fehlt noch
        throw
    }
    $up = New-Object System.Collections.Specialized.OrderedDictionary
    foreach ($n in $local.Keys) {
        $a = $local[$n]; $b = $null; if ($web.Contains($n)) { $b = $web[$n] }
        if ($a['at'] -gt 0 -and ($null -eq $b -or $a['at'] -gt $b['at'])) { $up[$n] = $a }
    }
    if ($up.Count -gt 0) {
        [void](Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_prio_push' ([ordered]@{ p_guild = $cfg.guild; p_lists = $up; p_secret = $cfg.password }))
        foreach ($n in $up.Keys) { $web[$n] = $up[$n] }
    }
    $down = New-Object System.Collections.Specialized.OrderedDictionary
    foreach ($n in $web.Keys) {
        $b = $web[$n]; $a = $null; if ($local.Contains($n)) { $a = $local[$n] }
        if ($b['at'] -gt 0 -and ($null -eq $a -or $b['at'] -gt $a['at'])) { $down[$n] = $b }
    }
    return , $down
}

# Beitritte und Rerolls, die der Webapp fehlen (oder dort aelter sind), ergaenzen - ohne den Stand zu aendern
# (nexloot_council.sql: nexloot_meta_add). Rueckgabe: wie viele Eintraege hochgeladen wurden.
function Push-NexMeta($ctx, $target, $W) {
    $cfg = $ctx.cfg; $state = $ctx.state
    if ($null -eq $target) { return 0 }
    $now = Get-NexUnixNow
    if ($state.Contains('metaOff') -and $now -lt (Get-NexLong $state['metaOff'])) { return 0 }
    $hj = $null; $hm = $null
    if ($null -ne $W) { $hj = $W['joined']; $hm = $W['moved'] }
    $uj = New-Object System.Collections.Specialized.OrderedDictionary
    if ($null -ne $target['joined']) {
        foreach ($n in $target['joined'].Keys) {
            $v = Get-NexLong $target['joined'][$n]; $w = 0L
            if ($null -ne $hj -and $hj.Contains($n)) { $w = Get-NexLong $hj[$n] }
            if ($v -gt 0 -and ($w -le 0 -or $v -lt $w)) { $uj[$n] = $v }
        }
    }
    $um = New-Object System.Collections.Specialized.OrderedDictionary
    if ($null -ne $target['moved']) {
        foreach ($n in $target['moved'].Keys) {
            $x = $target['moved'][$n]; $y = $null
            if ($null -ne $hm -and $hm.Contains($n)) { $y = $hm[$n] }
            if ($null -eq $y -or (Get-NexLong $x['at']) -gt (Get-NexLong $y['at']) -or ((Get-NexLong $x['at']) -eq (Get-NexLong $y['at']) -and [string]::CompareOrdinal([string]$x['to'], [string]$y['to']) -gt 0)) { $um[$n] = $x }
        }
    }
    if ($uj.Count -eq 0 -and $um.Count -eq 0) { return 0 }
    try {
        [void](Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_meta_add' ([ordered]@{ p_guild = $cfg.guild; p_joined = $uj; p_moved = $um; p_secret = $cfg.password }))
    } catch {
        if (Test-NexMissingRpc ([string]$_) 'nexloot_meta_add') { $state['metaOff'] = $now + 21600; return 0 }
        throw
    }
    return ($uj.Count + $um.Count)
}

# Stimmen des Loot Council hochladen (nur wenn sich etwas geaendert hat)
function Push-NexVotes($ctx, $L) {
    $cfg = $ctx.cfg; $state = $ctx.state
    $votes = $L['_votes']
    if ($null -eq $votes -or $votes.Count -eq 0) { return }
    $now = Get-NexUnixNow
    if ($state.Contains('votesOff') -and $now -lt (Get-NexLong $state['votesOff'])) { return }
    $h = Get-NexSha256 (ConvertTo-NexJson $votes)
    if ($state.Contains('votesHash') -and $state['votesHash'] -eq $h) { return }
    try {
        [void](Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_votes_push' ([ordered]@{ p_guild = $cfg.guild; p_votes = $votes; p_secret = $cfg.password }))
    } catch {
        if (Test-NexMissingRpc ([string]$_) 'nexloot_votes_push') { $state['votesOff'] = $now + 21600; return }
        throw
    }
    $state['votesHash'] = $h
}

function Format-NexConflictReport($d, $L, $W, $items) {
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add('NexLoot Companion - Konflikt beim Abgleich (' + [DateTime]::Now.ToString('dd.MM.yyyy HH:mm', $script:NexInv) + ')')
    [void]$lines.Add('')
    [void]$lines.Add('Im Spiel und in der Webapp wurde unabhängig voneinander etwas geändert (z. B. zwei Raids,')
    [void]$lines.Add('ohne dass sich die Offiziere dazwischen im Spiel gesehen haben).')
    [void]$lines.Add('Damit alle wieder denselben Stand haben, gilt jetzt der Stand aus der Webapp (Stand ' + $d.Rev + ').')
    [void]$lines.Add('Er wird beim nächsten Einloggen bzw. /reload übernommen.')
    [void]$lines.Add('')
    [void]$lines.Add('Diese Änderungen aus DEINEM Spiel sind im Webapp-Stand nicht enthalten – bitte prüfen und')
    [void]$lines.Add('bei Bedarf im Spiel neu eintragen (/nex history add ... bzw. /nex coins ...):')
    [void]$lines.Add('')
    if (@($d.LostHist).Count -gt 0) {
        [void]$lines.Add('Einträge (Items und Coin-Änderungen):')
        $coinKeys = @{ 'C' = 'Coins geändert'; 'CG' = 'Coins für die Gruppe'; 'V' = 'Verfall'; 'CD' = 'aus der Datenbank gelöscht' }
        $lootKeys = @{ 'UPC' = 'Upgrade + Coins'; 'UP' = 'Upgrade'; 'ROS' = 'Raid OS'; 'OS' = 'OS/PvP'; 'PASS' = 'Passen';
            'MAN' = 'Von Hand'; 'DE' = 'Zum Entzaubern'; 'AUTO' = 'Automatisch' }
        foreach ($h in $d.LostHist) {
            $when = ([DateTime]'1970-01-01').AddSeconds([double]$h['t']).ToLocalTime().ToString('dd.MM. HH:mm', $script:NexInv)
            $why = ''
            if ($h.Contains('why')) { $why = '  Grund: ' + $h['why'] }
            if ($coinKeys.ContainsKey([string]$h['key'])) {
                $delta = -1 * [long]$h['cost']
                $sign = ''; if ($delta -gt 0) { $sign = '+' }
                [void]$lines.Add(('  {0}  {1}: {2} ({3}{4} Coins){5}' -f $when, $h['name'], $coinKeys[[string]$h['key']], $sign, $delta, $why))
                continue
            }
            $iname = 'Item ' + $h['id']
            if ($null -ne $items -and $items.Contains([string]$h['id'])) { $iname = $items[[string]$h['id']]['n'] }
            $label = [string]$h['key']
            if ($lootKeys.ContainsKey($label)) { $label = $lootKeys[$label] }
            [void]$lines.Add(('  {0}  {1}  ->  {2}  ({3}, {4} Coins)' -f $when, $iname, $h['name'], $label, $h['cost']))
        }
        [void]$lines.Add('')
    }
    if (@($d.LostCoins).Count -gt 0) {
        [void]$lines.Add('Coins, die abweichen (dein Spiel / Webapp):')
        foreach ($c in $d.LostCoins) {
            $b = 'nicht vorhanden'; if ($null -ne $c[2]) { $b = [string]$c[2] }
            [void]$lines.Add(('  {0}: {1} / {2}' -f $c[0], $c[1], $b))
        }
        [void]$lines.Add('')
    }
    [void]$lines.Add('Alle Stände sind zusätzlich in Supabase gesichert (Tabelle nexloot_snapshots).')
    return ($lines -join "`r`n")
}

# ---------------------------------------------------------------------------------------------
# Ein Abgleich. $ctx: @{ cfg; state (persistenter Zustand); dataDir }
# Rueckgabe: @{ Action; Message; Notify; Conflict; ReportPath; WebRev; LocalRev }
# ---------------------------------------------------------------------------------------------
function Invoke-NexSync($ctx) {
    $cfg = $ctx.cfg
    $state = $ctx.state
    $res = @{ Action = 'none'; Message = ''; Notify = $false; Conflict = $false; ReportPath = $null; WebRev = $null; LocalRev = $null; Target = $null; Web = $null; Local = $null; PrioError = $null; VoteError = $null; JoinError = $null }
    $L = $null
    try { $L = Read-NexSV $cfg.svPath } catch {
        $res.Action = 'svError'; $res.Message = 'WoW-Daten gerade nicht lesbar (WoW speichert noch?): ' + $_.Exception.Message
        return $res
    }
    $res.Local = $L # (1.7: Gildenliste fuer Invoke-NexRoster)
    $W = Get-NexWeb $cfg
    if ($null -ne $L) { $res.LocalRev = [long]$L['rev'] }
    if ($null -ne $W) { $res.WebRev = [long]$W['rev'] }
    $B = $null
    if ($state.Contains('base')) { $B = $state['base'] }
    $d = Get-NexDecision $L $W $B
    $now = Get-NexUnixNow
    $target = $null
    if ($null -ne $d.Core) { $target = New-NexTarget $d.Core $d.Rev $L $W }
    elseif ($d.Winner -eq 'L') { $target = New-NexTarget $L $d.Rev $L $W }
    elseif ($d.Winner -eq 'W') { $target = New-NexTarget $W $d.Rev $L $W }
    elseif ($null -ne $L) { $target = New-NexTarget $L $d.Rev $L $W }

    if ($d.Push -and $null -ne $target) {
        $r = Push-NexWeb $cfg $target
        if (-not $r['ok']) {
            $res.Action = 'retry'; $res.Message = 'Webapp hat inzwischen einen neueren Stand (' + $r['rev'] + ') – neuer Versuch gleich.'
            return $res
        }
        $res.WebRev = [long]$r['rev']
    } elseif ($null -ne $W -and $null -ne $target) {
        # Item-Namen, Klassen, Sessions ergaenzen, wenn das Spiel mehr weiss als die Webapp
        $needItems = $false; $needClasses = $false
        foreach ($k in $target['items'].Keys) { if (-not ([string]$k).StartsWith('_') -and -not $W['items'].Contains($k)) { $needItems = $true; break } }
        foreach ($k in $target['classes'].Keys) { if (-not $W['classes'].Contains($k) -or $W['classes'][$k] -ne $target['classes'][$k]) { $needClasses = $true; break } }
        $needSess = (ConvertTo-NexJson $target['sessions']) -ne (ConvertTo-NexJson $W['sessions'])
        if ($needItems -or $needClasses -or $needSess) {
            $s = $null; if ($needSess) { $s = $target['sessions'] }
            $io = New-Object System.Collections.Specialized.OrderedDictionary # ohne Merker (_decay): den schreibt nur der Discord-Teil
            foreach ($k in $target['items'].Keys) { if (-not ([string]$k).StartsWith('_')) { $io[$k] = $target['items'][$k] } }
            [void](Push-NexExtras $cfg $io $target['classes'] $s)
        }
    }

    # 1.13: Prio-Listen und Stimmen des Loot Council (NexLoot 0.50). Klappt das nicht, laeuft der Rest trotzdem.
    $prioW = $null
    if ($null -ne $L) {
        try { $prioW = Update-NexPrio $ctx $L $now } catch { $res.PrioError = [string]$_ }
        try { Push-NexVotes $ctx $L } catch { $res.VoteError = [string]$_ }
    }
    # 1.13: Beitritte und Rerolls, die die Webapp noch nicht hat - beim Hochladen sind sie schon im Stand
    if ($null -ne $W -and $null -ne $target -and -not $d.Push) {
        try { [void](Push-NexMeta $ctx $target $W) } catch { $res.JoinError = [string]$_ }
    }

    # 1.8: Raid-Setups aus der Webapp (hoechstens jede Minute abfragen; klappt das nicht, bleibt der letzte Stand)
    $setups = $null
    try { [void](Update-NexSetupsFeed $ctx $now) } catch { }
    if ($state.Contains('setupsFeed') -and $state['setupsFeed'] -is [System.Collections.IDictionary]) { $setups = $state['setupsFeed'] }
    if ($null -ne $target -and $cfg.addonPath) {
        $wdPath = Join-Path $cfg.addonPath 'WebData.lua'
        $sh = ''; if ($null -ne $setups) { $sh = [string]$setups['h'] }
        $ph = ''; if ($null -ne $prioW) { $ph = ConvertTo-NexJson $prioW }
        $h = Get-NexSha256 ((ConvertTo-NexJson $target['rev']) + (Get-NexCoreJson $target) + (ConvertTo-NexJson $target['perm']) + (ConvertTo-NexJson $target['sessions']) + (ConvertTo-NexJson $target['wipes']) + $sh + $ph)
        $baseRev = $null; if ($null -ne $L) { $baseRev = [long]$L['rev'] }
        $last = $null; if ($state.Contains('webData')) { $last = $state['webData'] }
        $stale = ($null -eq $last) -or ($last['hash'] -ne $h) -or ((Get-NexLong $last['baseRev'] (-1)) -ne (Get-NexLong $baseRev (-1))) -or ($now - (Get-NexLong $last['at']) -ge 1200) -or -not (Test-Path -LiteralPath $wdPath)
        if ($stale -and (Test-Path -LiteralPath $cfg.addonPath)) {
            Write-NexWebData $wdPath $target $baseRev $now $setups $prioW
            $state['webData'] = [ordered]@{ hash = $h; rev = [long]$target['rev']; baseRev = $baseRev; at = $now }
        }
    }

    if ($d.Conflict) {
        $report = Format-NexConflictReport $d $L $W $target['items']
        $p = Join-Path $ctx.dataDir ('Konflikt-' + [DateTime]::Now.ToString('yyyy-MM-dd-HHmm', $script:NexInv) + '.txt')
        [System.IO.File]::WriteAllText($p, $report, $script:NexUtf8)
        $res.Conflict = $true; $res.ReportPath = $p; $res.Notify = $true
        $res.Action = 'conflict'
        $res.Message = 'Konflikt: Spiel und Webapp wurden getrennt geändert. Es gilt der Webapp-Stand – deine abweichenden Einträge stehen im Bericht.'
    } elseif ($null -ne $d.Core) {
        $res.Action = 'decay'
        if ($d.Decay) { $res.Message = 'Coin-Verfall aus der Datenbank auf deinen Spielstand angewendet (Stand ' + $d.Rev + ').' }
        else { $res.Message = 'Verfall war im Spiel schon gemacht - nicht doppelt abgezogen (Stand ' + $d.Rev + ').' }
        $res.Notify = $true
        $state['notifiedPull'] = $d.Rev # nicht gleich noch einmal als "neuer Stand" melden
    } elseif ($d.Winner -eq 'L' -and $d.Push) {
        $res.Action = 'push'; $res.Message = 'Stand ' + $d.Rev + ' in die Webapp hochgeladen.'
        if ($d.WebData) { $res.Message += ' (Im Spiel /reload, damit die Stand-Nummer passt.)' }
    } elseif ($d.Winner -eq 'W' -and $d.WebData) {
        $res.Action = 'pull'
        $res.Message = 'Neuer Stand ' + $d.Rev + ' aus der Webapp – wird beim nächsten Einloggen bzw. /reload im Spiel übernommen.'
        $lastPull = 0L; if ($state.Contains('notifiedPull')) { $lastPull = Get-NexLong $state['notifiedPull'] }
        if ($lastPull -ne $d.Rev) { $res.Notify = $true; $state['notifiedPull'] = $d.Rev }
    } else {
        $res.Action = 'none'; $res.Message = 'Alles abgeglichen (Stand ' + $d.Rev + ').'
    }
    if ($null -ne $L) { $state['base'] = Get-NexBase $L }
    $state['lastOk'] = $now
    $res.Target = $target
    $res.Web = $W
    return $res
}

# ---------------------------------------------------------------------------------------------
# Discord (ab 1.3): nach jedem Raid eine Zusammenfassung ueber einen Webhook (kein Bot noetig).
# Die Webhook-Adresse ist geheim (wie ein Passwort): steht nur verschluesselt in config.json, nie im Protokoll.
# Wer postet? Der Companion des Raidleiters (Host der Session) sofort, alle anderen erst nach 30-40 Minuten
# (falls der Host keinen Companion mit Webhook hat). Gepostet wird pro Session einmal ("dp" in der Webapp).
# ---------------------------------------------------------------------------------------------
$script:NexKeyLabels = @{ 'BIS' = 'BiS'; 'UPC' = 'Nex-Coins'; 'UP' = 'Upgrade'; 'ROS' = 'Raid OS'; 'OS' = 'Offspec'; 'TM' = 'Transmog'; 'PASS' = 'Passen'
    'MAN' = 'Von Hand'; 'DE' = 'Entzaubern'; 'AUTO' = 'Automatisch' }
$script:NexCoinKeys = @{ 'C' = $true; 'CG' = $true; 'V' = $true; 'CD' = $true }

function Test-NexWebhookUrl([string] $Url) {
    return ($Url -match '^https://(?:(?:ptb|canary)\.)?discord(?:app)?\.com/api/webhooks/\d+/[A-Za-z0-9_\-]+$')
}

# Text fuer Discord: Markdown-Zeichen entschaerfen, @-Erwaehnungen unschaedlich machen
function ConvertTo-NexDiscordText([string] $s) {
    if (-not $s) { return '' }
    $s = [regex]::Replace($s, '([\\*_~`|>\[\]])', '\$1')
    return $s.Replace('@', "@" + [char]0x200B)
}

function Format-NexDate([long] $t, [string] $fmt) {
    return ([DateTime]'1970-01-01').AddSeconds([double]$t).ToLocalTime().ToString($fmt, $script:NexInv)
}

# Links zu den Items: Wowhead, Bereich "Forever" (www.wowhead.com/forever/item=<ID>)
$script:NexWowhead = 'https://www.wowhead.com/forever/item='
$script:NexDays = @('So', 'Mo', 'Di', 'Mi', 'Do', 'Fr', 'Sa')
function Get-NexEmoji([int[]] $cp) { return (($cp | ForEach-Object { [char]::ConvertFromUtf32($_) }) -join '') }

# Discord zaehlt pro Nachricht Titel, Beschreibung, Fusszeile usw. aller Embeds (hoechstens 6000 Zeichen)
function Get-NexEmbedSize($em) {
    $n = 0
    foreach ($k in @('title', 'description')) { if ($em.Contains($k)) { $n += ([string]$em[$k]).Length } }
    if ($em.Contains('footer')) { $n += ([string]$em['footer']['text']).Length }
    return $n
}

# Zeilen auf Abschnitte verteilen (je hoechstens $Max Zeichen); eine Zeile darf selbst Zeilenumbrueche enthalten
function Split-NexLines($Lines, [int] $Max) {
    $parts = New-Object System.Collections.ArrayList
    $cur = ''
    foreach ($l in $Lines) {
        $add = [string]$l
        if ($cur -eq '') { $cur = $add }
        elseif (($cur.Length + 1 + $add.Length) -gt $Max) { [void]$parts.Add($cur); $cur = $add }
        else { $cur += "`n" + $add }
    }
    if ($cur -ne '') { [void]$parts.Add($cur) }
    return , $parts
}

# Item-Name als Link zu seiner Seite bei Wowhead (englisch, wie die Item-Namen aus dem Spiel)
# Name einer Wahl: was die Gilde eingestellt hat (NexLoot 0.25), sonst der Standard
function Get-NexKeyLabel($target, [string] $Key) {
    $ch = $null; if ($null -ne $target) { $ch = $target['choices'] }
    if ($null -ne $ch -and $null -ne $ch['l'] -and $ch['l'].Contains($Key) -and [string]$ch['l'][$Key]) { return (ConvertTo-NexDiscordText ([string]$ch['l'][$Key])) }
    if ($script:NexKeyLabels.ContainsKey($Key)) { return $script:NexKeyLabels[$Key] }
    return $Key
}

function Get-NexItemLink($items, [string] $id) {
    $info = $null; if ($null -ne $items -and $items.Contains($id)) { $info = $items[$id] }
    $name = 'Item ' + $id; if ($null -ne $info -and $info['n']) { $name = [string]$info['n'] }
    return ('[{0}]({1}{2})' -f (ConvertTo-NexDiscordText $name), $script:NexWowhead, $id)
}

# Nachrichten fuer eine Session (meist eine): oben der Raid mit Items (1.13: mit Council-Ergebnis) und Raid-Punkten.
# Nex-Coins (untereinander, sortiert) nur noch, wenn in diesem Raid Coins geaendert wurden (alte Sessions, vor NexLoot 0.50).
function New-NexDiscordMessages($target, $e, [string] $WebUrl = '') {
    $sid = Get-NexLong $e['sid']
    $items = $target['items']
    $awards = New-Object System.Collections.ArrayList
    $cg = New-Object System.Collections.ArrayList
    $delta = @{} # Coins-Aenderung in diesem Raid je Spieler
    foreach ($h in $target['history']) {
        if ((Get-NexLong $h['s']) -ne $sid) { continue }
        $k = [string]$h['key']
        $cost = Get-NexLong $h['cost']
        if ($k -eq 'CG') {
            [void]$cg.Add($h)
            foreach ($n in @($h['p'])) { if ($n) { $delta[[string]$n] = (Get-NexLong $delta[[string]$n]) - $cost } }
        } elseif ($k -eq 'C') {
            $delta[[string]$h['name']] = (Get-NexLong $delta[[string]$h['name']]) - $cost
        } elseif (-not $script:NexCoinKeys.ContainsKey($k) -and (Get-NexLong $h['id']) -gt 0) {
            [void]$awards.Add($h)
            if ($cost -ne 0) { $delta[[string]$h['name']] = (Get-NexLong $delta[[string]$h['name']]) - $cost }
        }
    }
    $arrow = Get-NexEmoji 0x21B3
    $itemLines = New-Object System.Collections.ArrayList
    foreach ($h in ($awards | Sort-Object { Get-NexLong $_['t'] })) {
        $lk = Get-NexItemLink $items ([string](Get-NexLong $h['id']))
        $label = Get-NexKeyLabel $target ([string]$h['key'])
        $cost = Get-NexLong $h['cost']
        $c = ''; if ($cost -gt 0) { $c = ' · −' + $cost + ' Coins' } elseif ($cost -lt 0) { $c = ' · +' + (-$cost) + ' Coins' }
        $cw = ''; if ([string]$h['why']) { $cw = ' · ' + (ConvertTo-NexDiscordText ([string]$h['why'])) } # 1.13: "Council 3:1" / "Plündermeister"
        [void]$itemLines.Add('**' + $lk + "**`n" + $arrow + ' **' + (ConvertTo-NexDiscordText ([string]$h['name'])) + '** · ' + $label + $c + $cw)
    }
    $none = New-Object System.Collections.ArrayList
    foreach ($it in @($e['items'])) {
        if (-not ($it -is [System.Collections.IDictionary])) { continue }
        $w = [string]$it['w']
        $id = [string](Get-NexLong $it['id'])
        if ($w -eq '-') { [void]$none.Add((Get-NexItemLink $items $id)) }
        elseif ($awards.Count -eq 0 -and $w) { # keine Historie (z. B. geloescht): was in der Session steht
            [void]$itemLines.Add('**' + (Get-NexItemLink $items $id) + "**`n" + $arrow + ' **' + (ConvertTo-NexDiscordText $w) + '**')
        }
    }
    $cgLines = New-Object System.Collections.ArrayList
    foreach ($h in ($cg | Sort-Object { Get-NexLong $_['t'] })) {
        $amt = -1 * (Get-NexLong $h['cost'])
        $sign = ''; if ($amt -gt 0) { $sign = '+' }
        $why = [string]$h['why']
        $txt = ConvertTo-NexDiscordText $why
        $ico = Get-NexEmoji 0x1F465
        $m = [regex]::Match($why, '^(\d+) Spieler( \(Ersatzbank\))?(?:: (.*))?$')
        if ($m.Success) {
            $txt = 'für ' + $m.Groups[1].Value + ' Spieler'
            if ($m.Groups[2].Success) { $txt += ' auf der Ersatzbank'; $ico = Get-NexEmoji 0x1FA91 }
            if ($m.Groups[3].Success -and $m.Groups[3].Value) { $txt += ' · ' + (ConvertTo-NexDiscordText $m.Groups[3].Value) }
        }
        [void]$cgLines.Add($ico + ' **' + $sign + $amt + '** ' + $txt)
    }
    # Kopf: Datum, Zeit, Raidleiter, wie viele dabei
    $name = [string]$e['name']; if (-not $name) { $name = 'Raid' }
    $start = Get-NexLong $e['start']; if ($start -le 0) { $start = $sid }
    $stop = Get-NexLong $e['stop']
    $d0 = ([DateTime]'1970-01-01').AddSeconds([double]$start).ToLocalTime()
    $head = (Get-NexEmoji 0x1F4C5) + ' **' + $script:NexDays[[int]$d0.DayOfWeek] + ', ' + $d0.ToString('dd.MM.yyyy', $script:NexInv) + '** · ' + $d0.ToString('HH:mm', $script:NexInv)
    if ($stop -gt 0) { $head += ' – ' + (Format-NexDate $stop 'HH:mm') }
    $head += ' Uhr' + "`n" + (Get-NexEmoji 0x1F451) + ' Raidleiter: **' + (ConvertTo-NexDiscordText ([string]$e['host'])) + '**'
    $mem = $e['members']
    if ($null -ne $mem -and @($mem).Count -gt 0) { $head += ' · ' + (Get-NexEmoji 0x1F465) + ' **' + @($mem).Count + '** dabei' }
    $bch = $e['bench'] # 1.13: Ersatzbank laut Raid-Setup (NexLoot 0.50)
    if ($null -ne $bch -and @($bch).Count -gt 0) { $head += ' (+' + @($bch).Count + ' Ersatzbank)' }
    # Raid: Items, Kein Interesse, Raid-Punkte (zur Not werden Items gekuerzt - alles steht in der Webapp)
    $tail = ''
    if ($none.Count -gt 0) { $tail += "`n" + (Get-NexEmoji 0x1F6AB) + ' Kein Interesse: ' + ($none -join ', ') }
    if ($cgLines.Count -gt 0) { $tail += "`n## " + (Get-NexEmoji 0x2B50) + " Raid-Punkte`n" + ($cgLines -join "`n") }
    $itemHead = "`n`n## " + (Get-NexEmoji 0x1F381) + ' Items (' + $itemLines.Count + ")`n"
    $body = ''
    $shown = 0
    foreach ($l in $itemLines) {
        if (($head.Length + $itemHead.Length + $body.Length + $l.Length + $tail.Length + 80) -gt 4000) { break }
        if ($body -ne '') { $body += "`n" }
        $body += $l
        $shown++
    }
    if ($itemLines.Count -eq 0) { $body = 'Keine Items vergeben.' }
    elseif ($shown -lt $itemLines.Count) { $body += "`n… und " + ($itemLines.Count - $shown) + ' weitere (alle in der Webapp)' }
    $raid = [ordered]@{ title = ((Get-NexEmoji 0x2694, 0xFE0F) + ' ' + $name); description = ($head + $itemHead + $body + $tail); color = 16765184 }
    if ($raid['title'].Length -gt 250) { $raid['title'] = $raid['title'].Substring(0, 250) }
    if ($WebUrl -match '^https?://') { $raid['url'] = $WebUrl }
    # Nex-Coins: alle Spieler untereinander, meiste oben, einfach durchnummeriert (gleich viele: nach Namen);
    # dahinter die Aenderung in diesem Raid
    $names = New-Object System.Collections.ArrayList
    foreach ($n in $target['coins'].Keys) { [void]$names.Add([string]$n) }
    $coinLines = New-Object System.Collections.ArrayList
    $i = 0
    foreach ($n in ($names | Sort-Object @{ Expression = { - [long]$target['coins'][$_] } }, @{ Expression = { $_ } })) {
        $i++
        $v = [long]$target['coins'][$n]
        $badge = '`' + $i + '.`'
        $val = [string]$v; if ($v -lt 0) { $val = '−' + (-$v) }
        $dd = Get-NexLong $delta[$n]
        $dt = ''; if ($dd -gt 0) { $dt = ' (+' + $dd + ')' } elseif ($dd -lt 0) { $dt = ' (−' + (-$dd) + ')' }
        [void]$coinLines.Add($badge + ' ' + (ConvertTo-NexDiscordText $n) + ' · **' + $val + '**' + $dt)
    }
    $embeds = New-Object System.Collections.ArrayList
    [void]$embeds.Add($raid)
    # 1.13 (NexLoot 0.50, Loot Council): keine Nex-Coins-Liste mehr - nur noch, wenn in diesem Raid doch Coins geaendert wurden
    $coinRaid = $false; foreach ($n in $delta.Keys) { if ((Get-NexLong $delta[$n]) -ne 0) { $coinRaid = $true; break } }
    if ($coinRaid) {
        $coinHead = '## ' + (Get-NexEmoji 0x1F4B0) + ' Nex-Coins'
        $parts = Split-NexLines $coinLines (4000 - $coinHead.Length - 20)
        for ($j = 0; $j -lt $parts.Count; $j++) {
            $hd = $coinHead; if ($j -gt 0) { $hd += ' (Fortsetzung)' }
            [void]$embeds.Add([ordered]@{ description = ($hd + "`n" + $parts[$j]); color = 16765184 })
        }
    }
    $last = $embeds[$embeds.Count - 1]
    $ft = 'NexLoot · Stand ' + $target['rev']; if ($coinRaid) { $ft += ' · Coins nach dem Raid' } else { $ft += ' · Loot Council' }
    $last['footer'] = [ordered]@{ text = $ft }
    if ($stop -gt 0) { $last['timestamp'] = ([DateTime]'1970-01-01').AddSeconds([double]$stop).ToString('yyyy-MM-ddTHH:mm:ssZ', $script:NexInv) }
    # auf Nachrichten verteilen: je hoechstens 10 Embeds und 5800 Zeichen
    $msgs = New-Object System.Collections.ArrayList
    $cur = New-Object System.Collections.ArrayList; $size = 0
    foreach ($em in $embeds) {
        $sz = Get-NexEmbedSize $em
        if ($cur.Count -gt 0 -and ($cur.Count -ge 10 -or ($size + $sz) -gt 5800)) {
            [void]$msgs.Add($cur); $cur = New-Object System.Collections.ArrayList; $size = 0
        }
        [void]$cur.Add($em); $size += $sz
    }
    if ($cur.Count -gt 0) { [void]$msgs.Add($cur) }
    $out = New-Object System.Collections.ArrayList
    foreach ($list in $msgs) {
        [void]$out.Add([ordered]@{ username = 'NexLoot'; embeds = $list; allowed_mentions = [ordered]@{ parse = (New-Object System.Collections.ArrayList) } })
    }
    return , $out
}
# 1.5: alle Historie-Schluessel einer Session (Items, Raid-Punkte, Coin-Aenderungen) - sortiert
function Get-NexSessKeys($target, [long] $Sid) {
    $keys = New-Object System.Collections.ArrayList
    foreach ($h in $target['history']) { if ((Get-NexLong $h['s']) -eq $Sid) { [void]$keys.Add((Get-NexHistKey $h)) } }
    $sorted = New-Object System.Collections.ArrayList
    foreach ($k in ($keys | Sort-Object)) { [void]$sorted.Add([string]$k) }
    return , $sorted
}
function Get-NexKeyDiff($Before, $Now) {
    $b = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($k in $Before) { [void]$b.Add([string]$k) }
    $nw = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($k in $Now) { [void]$nw.Add([string]$k) }
    $res = @{ Added = (New-Object System.Collections.ArrayList); Removed = (New-Object System.Collections.ArrayList) }
    foreach ($k in $Now) { if (-not $b.Contains([string]$k)) { [void]$res.Added.Add([string]$k) } }
    foreach ($k in $Before) { if (-not $nw.Contains([string]$k)) { [void]$res.Removed.Add([string]$k) } }
    return $res
}
# Schluessel "t|name|id|cost|key" -> Eintrag (fuer zurueckgenommene Eintraege, die es nicht mehr gibt)
function ConvertFrom-NexHistKey([string] $K) {
    $p = $K.Split('|')
    if ($p.Count -lt 5) { return $null }
    $h = New-Object System.Collections.Specialized.OrderedDictionary
    $h['t'] = Get-NexLong $p[0]; $h['name'] = $p[1]; $h['id'] = Get-NexLong $p[2]; $h['cost'] = Get-NexLong $p[3]; $h['key'] = $p[4]
    return $h
}
# 1.5: Korrektur zu einer schon geposteten Session: nur was neu dazugekommen bzw. zurueckgenommen wurde
function New-NexDiscordCorrection($target, $e, $Diff, [string] $WebUrl = '') {
    $items = $target['items']
    $byKey = @{}
    foreach ($h in $target['history']) { $byKey[(Get-NexHistKey $h)] = $h }
    $arrow = Get-NexEmoji 0x21B3
    $plus = Get-NexEmoji 0x2795
    $minus = Get-NexEmoji 0x274C
    $loot = New-Object System.Collections.ArrayList
    $pts = New-Object System.Collections.ArrayList
    $who = New-Object 'System.Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal)
    $rows = New-Object System.Collections.ArrayList
    foreach ($k in $Diff.Removed) { $h = ConvertFrom-NexHistKey $k; if ($null -ne $h) { [void]$rows.Add(@{ H = $h; Gone = $true }) } }
    foreach ($k in $Diff.Added) { if ($byKey.ContainsKey($k)) { [void]$rows.Add(@{ H = $byKey[$k]; Gone = $false }) } }
    foreach ($r in ($rows | Sort-Object { Get-NexLong $_.H['t'] })) {
        $h = $r.H
        $kk = [string]$h['key']
        $cost = Get-NexLong $h['cost']
        $nm = ConvertTo-NexDiscordText ([string]$h['name'])
        if ($kk -eq 'CG') {
            $amt = -1 * $cost; $sign = ''; if ($amt -gt 0) { $sign = '+' }
            $txt = '**' + $sign + $amt + '** Raid-Punkte'
            if ($r.Gone) { [void]$pts.Add($minus + ' ~~' + $txt + '~~ zurückgenommen') }
            else {
                $why = [string]$h['why']; if ($why) { $txt += ' · ' + (ConvertTo-NexDiscordText $why) }
                [void]$pts.Add($plus + ' ' + $txt)
            }
            foreach ($n in @($h['p'])) { if ($n) { [void]$who.Add([string]$n) } }
        } elseif ($kk -eq 'C') {
            $amt = -1 * $cost; $sign = ''; if ($amt -gt 0) { $sign = '+' }
            $txt = '**' + $nm + '** ' + $sign + $amt + ' Coins'
            if ($r.Gone) { [void]$pts.Add($minus + ' ~~' + $txt + '~~') } else { [void]$pts.Add($plus + ' ' + $txt) }
            [void]$who.Add([string]$h['name'])
        } elseif (-not $script:NexCoinKeys.ContainsKey($kk) -and (Get-NexLong $h['id']) -gt 0) {
            $lk = Get-NexItemLink $items ([string](Get-NexLong $h['id']))
            $c = ''; if ($cost -gt 0) { $c = ' · −' + $cost + ' Coins' } elseif ($cost -lt 0) { $c = ' · +' + (-$cost) + ' Coins' }
            if ($r.Gone) {
                $back = ''; if ($cost -gt 0) { $back = ' · ' + $cost + ' Coins zurück' }
                [void]$loot.Add($minus + ' ~~**' + $lk + "**~~`n" + $arrow + ' ~~**' + $nm + '**~~ · zurückgenommen' + $back)
            } else {
                $cw = ''; if ([string]$h['why']) { $cw = ' · ' + (ConvertTo-NexDiscordText ([string]$h['why'])) } # 1.13: Council-Ergebnis
                [void]$loot.Add($plus + ' **' + $lk + "**`n" + $arrow + ' **' + $nm + '** · ' + (Get-NexKeyLabel $target $kk) + $c + $cw)
            }
            if ($cost -ne 0) { [void]$who.Add([string]$h['name']) }
        }
    }
    $name = [string]$e['name']; if (-not $name) { $name = 'Raid' }
    $sid = Get-NexLong $e['sid']
    $start = Get-NexLong $e['start']; if ($start -le 0) { $start = $sid }
    $d0 = ([DateTime]'1970-01-01').AddSeconds([double]$start).ToLocalTime()
    $desc = (Get-NexEmoji 0x1F4C5) + ' **' + $script:NexDays[[int]$d0.DayOfWeek] + ', ' + $d0.ToString('dd.MM.yyyy', $script:NexInv) + '** · nachträglich geändert'
    if ($loot.Count -gt 0) { $desc += "`n`n## " + (Get-NexEmoji 0x1F381) + " Items`n" + ($loot -join "`n") }
    if ($pts.Count -gt 0) { $desc += "`n`n## " + (Get-NexEmoji 0x2B50) + " Raid-Punkte und Coins`n" + ($pts -join "`n") }
    if ($who.Count -gt 0) {
        $cl = New-Object System.Collections.ArrayList
        foreach ($n in $who) {
            $v = 0L; if ($target['coins'].Contains($n)) { $v = [long]$target['coins'][$n] }
            $val = [string]$v; if ($v -lt 0) { $val = '−' + (-$v) }
            [void]$cl.Add((ConvertTo-NexDiscordText $n) + ' · **' + $val + '**')
        }
        $desc += "`n`n## " + (Get-NexEmoji 0x1F4B0) + " Nex-Coins jetzt`n" + ($cl -join "`n")
    }
    if ($desc.Length -gt 4000) { $desc = $desc.Substring(0, 3990) + "`n…" }
    $em = [ordered]@{ title = ((Get-NexEmoji 0x270F, 0xFE0F) + ' Korrektur: ' + $name); description = $desc; color = 16747546 }
    if ($em['title'].Length -gt 250) { $em['title'] = $em['title'].Substring(0, 250) }
    if ($WebUrl -match '^https?://') { $em['url'] = $WebUrl }
    $em['footer'] = [ordered]@{ text = ('NexLoot · Stand ' + $target['rev'] + ' · Korrektur') }
    $stop = Get-NexLong $e['stop']
    if ($stop -gt 0) { $em['timestamp'] = ([DateTime]'1970-01-01').AddSeconds([double]$stop).ToString('yyyy-MM-ddTHH:mm:ssZ', $script:NexInv) }
    $out = New-Object System.Collections.ArrayList
    [void]$out.Add([ordered]@{ username = 'NexLoot'; embeds = @($em); allowed_mentions = [ordered]@{ parse = (New-Object System.Collections.ArrayList) } })
    return , $out
}

# (aeltere Aufrufe: nur die erste Nachricht)
function New-NexDiscordPayload($target, $e, [string] $WebUrl = '') { return (New-NexDiscordMessages $target $e $WebUrl)[0] }

# Mehrere Nachrichten nacheinander. Gilt als gepostet, sobald die erste angekommen ist.
function Send-NexDiscordAll([string] $Url, $Messages) {
    $first = $null
    $sent = 0
    foreach ($m in $Messages) {
        $r = Send-NexDiscord $Url $m
        if (-not $r.Ok -and $r.Retry -gt 0 -and $sent -gt 0 -and $r.Retry -le 10) { Start-Sleep -Seconds $r.Retry; $r = Send-NexDiscord $Url $m }
        if ($null -eq $first) { $first = $r }
        if (-not $r.Ok) {
            if ($sent -eq 0) { return $r }
            $first.Message = 'Discord: Teil ' + ($sent + 1) + ' von ' + @($Messages).Count + ' fehlt (' + $r.Message + ')'
            break
        }
        $sent++
    }
    $first.Sent = $sent
    return $first
}

# An den Webhook schicken. Rueckgabe: @{ Ok; Retry (Sekunden, bei 429); Message } - ohne die Adresse
function Send-NexDiscord([string] $Url, $Payload) {
    $r = @{ Ok = $false; Retry = 0; Message = '' }
    if (-not $Url) { $r.Message = 'kein Webhook eingetragen'; return $r }
    $body = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-NexJson $Payload))
    try {
        $resp = Invoke-WebRequest -Uri $Url -Method POST -Body $body -ContentType 'application/json; charset=utf-8' -TimeoutSec 20 -UseBasicParsing
        $r.Ok = $true
        return $r
    } catch {
        $code = 0
        try { $code = [int]$_.Exception.Response.StatusCode } catch { }
        $msg = Get-NexErrorText $_
        if ($code -eq 429) {
            $r.Retry = 5
            try { $j = ConvertFrom-NexJson $_.ErrorDetails.Message; if ($j['retry_after']) { $r.Retry = [math]::Ceiling([double]$j['retry_after']) } } catch { }
            $r.Message = 'Discord: zu viele Nachrichten, gleich noch einmal'
        } elseif ($code -eq 404 -or $code -eq 401) {
            $r.Message = 'Discord: Webhook gibt es nicht mehr (in Discord gelöscht?) – bitte in den Einstellungen neu eintragen'
        } else {
            $r.Message = 'Discord: ' + $msg
        }
        $r.Message = $r.Message.Replace($Url, '(Webhook)')
        return $r
    }
}

# ---------------------------------------------------------------------------------------------
# 1.6: Woechentlicher Verfall bei Discord - genau einmal, auch wenn mehrere Offiziere die Companion-App haben.
# Merker in der Webapp (bei den Item-Namen unter "_decay"):
#   c / ct / v = wer gerade postet (reserviert), seit wann, fuer welchen Verfall;  dp / by = gepostet (Zeit des Verfalls), von wem.
# Ablauf: 5-15 Minuten nach dem Verfall (je nach Name verschieden) reserviert ein Companion, sieht 20 Sekunden spaeter
# nach, ob die Reservierung noch seine ist, und postet erst dann. Alle anderen sehen Reservierung bzw. Merker und posten nicht.
# ---------------------------------------------------------------------------------------------
function Get-NexLastDecay($target) {
    $v = $null
    foreach ($h in $target['history']) {
        if ([string]$h['key'] -eq 'V' -and ($null -eq $v -or (Get-NexLong $h['t']) -gt (Get-NexLong $v['t']))) { $v = $h }
    }
    return $v
}

# Nachrichten an Discord packen: je hoechstens 10 Embeds und 5800 Zeichen
function ConvertTo-NexDiscordMsgList($Embeds) {
    $msgs = New-Object System.Collections.ArrayList
    $cur = New-Object System.Collections.ArrayList; $size = 0
    foreach ($em in $Embeds) {
        $sz = Get-NexEmbedSize $em
        if ($cur.Count -gt 0 -and ($cur.Count -ge 10 -or ($size + $sz) -gt 5800)) {
            [void]$msgs.Add($cur); $cur = New-Object System.Collections.ArrayList; $size = 0
        }
        [void]$cur.Add($em); $size += $sz
    }
    if ($cur.Count -gt 0) { [void]$msgs.Add($cur) }
    $out = New-Object System.Collections.ArrayList
    foreach ($list in $msgs) {
        [void]$out.Add([ordered]@{ username = 'NexLoot'; embeds = $list; allowed_mentions = [ordered]@{ parse = (New-Object System.Collections.ArrayList) } })
    }
    return , $out
}

# Nachricht zum Verfall: Datum, was passiert ist, darunter alle Spieler mit ihren Nex-Coins (meiste oben)
function New-NexDecayMessages($target, $v, [string] $WebUrl = '') {
    $pct = 10; $wk = 1
    $info = Get-NexDecayInfo ([string]$v['why'])
    if ($null -ne $info) { $pct = $info[0]; $wk = $info[1] }
    $t = Get-NexLong $v['t']
    $d0 = ([DateTime]'1970-01-01').AddSeconds([double]$t).ToLocalTime()
    $desc = (Get-NexEmoji 0x1F4C5) + ' **' + $script:NexDays[[int]$d0.DayOfWeek] + ', ' + $d0.ToString('dd.MM.yyyy', $script:NexInv) + '** · ' + $d0.ToString('HH:mm', $script:NexInv) + ' Uhr'
    if ($wk -gt 1) { $desc += "`n" + 'Nachgeholt für **' + $wk + ' Wochen**: alle Nex-Coins ' + $wk + '× um **' + $pct + ' %** verringert (abgerundet).' }
    else { $desc += "`n" + 'Alle Nex-Coins wurden um **' + $pct + ' %** verringert (abgerundet).' }
    $names = New-Object System.Collections.ArrayList
    foreach ($n in $target['coins'].Keys) { [void]$names.Add([string]$n) }
    $desc += "`n" + (Get-NexEmoji 0x1F465) + ' **' + $names.Count + '** Spieler'
    $coinLines = New-Object System.Collections.ArrayList
    $i = 0
    foreach ($n in ($names | Sort-Object @{ Expression = { - [long]$target['coins'][$_] } }, @{ Expression = { $_ } })) {
        $i++
        $val = [long]$target['coins'][$n]
        $vs = [string]$val; if ($val -lt 0) { $vs = '−' + (-$val) }
        [void]$coinLines.Add('`' + $i + '.` ' + (ConvertTo-NexDiscordText $n) + ' · **' + $vs + '**')
    }
    $title = (Get-NexEmoji 0x1F4C9) + ' Wöchentlicher Verfall −' + $pct + ' %'
    $first = [ordered]@{ title = $title; description = $desc; color = 9206502 }
    if ($WebUrl -match '^https?://') { $first['url'] = $WebUrl }
    $embeds = New-Object System.Collections.ArrayList
    [void]$embeds.Add($first)
    $coinHead = '## ' + (Get-NexEmoji 0x1F4B0) + ' Nex-Coins'
    if ($coinLines.Count -eq 0) { [void]$coinLines.Add('Noch keine Spieler mit Coins.') }
    $parts = Split-NexLines $coinLines (4000 - $coinHead.Length - 20)
    for ($j = 0; $j -lt $parts.Count; $j++) {
        $hd = $coinHead; if ($j -gt 0) { $hd += ' (Fortsetzung)' }
        [void]$embeds.Add([ordered]@{ description = ($hd + "`n" + $parts[$j]); color = 9206502 })
    }
    $last = $embeds[$embeds.Count - 1]
    $last['footer'] = [ordered]@{ text = ('NexLoot · Stand ' + $target['rev'] + ' · Coins nach dem Verfall') }
    $last['timestamp'] = ([DateTime]'1970-01-01').AddSeconds([double]$t).ToString('yyyy-MM-ddTHH:mm:ssZ', $script:NexInv)
    return ConvertTo-NexDiscordMsgList $embeds
}

function Push-NexDecayMark($cfg, $Mark) {
    $it = New-Object System.Collections.Specialized.OrderedDictionary
    $it['_decay'] = $Mark
    return Push-NexExtras $cfg $it $null $null
}

# Teil von Invoke-NexDiscord. $out wird ergaenzt (Posted, Message, Error)
function Invoke-NexDecayPost($ctx, $target, [long] $Now, [int] $Jit, $out) {
    $cfg = $ctx.cfg
    $state = $ctx.state
    $v = Get-NexLastDecay $target
    if ($null -eq $v) { return }
    $vt = Get-NexLong $v['t']
    # nur neue Verfaelle (nach dem Eintragen des Webhooks, hoechstens 2 Tage alt)
    if ($vt -lt (Get-NexLong $cfg.discordSince) -or ($Now - $vt) -gt 2 * 86400 -or $vt -gt $Now + 600) { return }
    $me = ([string]$cfg.name).Trim()
    $mk = $null; if ($target['items'].Contains('_decay')) { $mk = $target['items']['_decay'] }
    if ($null -ne $mk -and (Get-NexLong $mk['dp']) -ge $vt) {
        if ((Get-NexLong $state['decayDone']) -lt $vt) { $state['decayDone'] = $vt; $state['decayBy'] = [string]$mk['by'] }
        return
    }
    if ((Get-NexLong $state['decayDone']) -ge $vt) {
        # schon gepostet (hier gemerkt), aber der Merker fehlt in der Webapp: wieder eintragen, nicht neu posten
        $by = [string]$state['decayBy']; if (-not $by) { $by = $me }
        try { [void](Push-NexDecayMark $cfg ([ordered]@{ dp = $vt; by = $by })) } catch { }
        return
    }
    if ($Now - $vt -lt 300 + $Jit) { return }
    # frisch aus der Webapp: hat inzwischen jemand gepostet oder reserviert?
    $fresh = $null
    try { $fresh = Get-NexWeb $cfg } catch { return }
    if ($null -eq $fresh) { return }
    $fm = $null; if ($fresh['items'].Contains('_decay')) { $fm = $fresh['items']['_decay'] }
    if ($null -ne $fm -and (Get-NexLong $fm['dp']) -ge $vt) { $state['decayDone'] = $vt; $state['decayBy'] = [string]$fm['by']; return }
    $cv = 0L; $cby = ''; $cat = 0L
    if ($null -ne $fm) { $cv = Get-NexLong $fm['v']; $cby = [string]$fm['c']; $cat = Get-NexLong $fm['ct'] }
    if ($cv -eq $vt -and $cby -eq $me) {
        if ($Now - $cat -lt 20) { return } # kurz warten: falls ein anderer gleichzeitig reserviert hat, gewinnt der Letzte
        $src = $fresh; if ($null -eq (Get-NexLastDecay $fresh)) { $src = $target }
        $msgs = New-NexDecayMessages $src $v ([string]$cfg.webUrl)
        $r = Send-NexDiscordAll ([string]$cfg.discordUrl) $msgs
        if (-not $r.Ok) {
            $out.Error = $r.Message
            if ($r.Retry -gt 0) { $state['discordWait'] = $Now + $r.Retry } else { $state['discordWait'] = $Now + 600 }
            return
        }
        $state['decayDone'] = $vt; $state['decayBy'] = $me
        $mark = [ordered]@{ dp = $vt; by = $me }
        try { [void](Push-NexDecayMark $cfg $mark) } catch { $out.Error = 'Discord-Merker nicht in der Webapp: ' + $_.Exception.Message }
        $out.Posted++
        $out.Message = 'Discord: Wöchentlicher Verfall gepostet.'
        return
    }
    if ($cv -eq $vt -and $cby -and [math]::Abs($Now - $cat) -lt 600) { return } # ein anderer Offizier postet gerade
    # reservieren (alter Merker bleibt erhalten)
    $mark = New-Object System.Collections.Specialized.OrderedDictionary
    if ($null -ne $fm -and (Get-NexLong $fm['dp']) -gt 0) { $mark['dp'] = Get-NexLong $fm['dp']; $mark['by'] = [string]$fm['by'] }
    $mark['c'] = $me; $mark['ct'] = $Now; $mark['v'] = $vt
    try { [void](Push-NexDecayMark $cfg $mark) } catch { }
}

# Nach dem Abgleich: fertige Raids posten, die noch niemand gepostet hat. $res = Ergebnis von Invoke-NexSync
function Invoke-NexDiscord($ctx, $res, [long] $Now = 0) {
    $cfg = $ctx.cfg
    $state = $ctx.state
    $out = @{ Posted = 0; Message = ''; Error = '' }
    if (-not $cfg.discordUrl -or $null -eq $res.Target) { return $out }
    if ($Now -le 0) { $Now = Get-NexUnixNow }
    $target = $res.Target
    if (-not $state.Contains('discord')) { $state['discord'] = New-Object System.Collections.Specialized.OrderedDictionary }
    $done = $state['discord']
    if (-not $state.Contains('discordKeys')) { $state['discordKeys'] = New-Object System.Collections.Specialized.OrderedDictionary }
    $doneKeys = $state['discordKeys'] # (1.5) was gepostet wurde, falls der Merker die Webapp nicht erreicht
    foreach ($k in @($doneKeys.Keys)) { if (-not $done.Contains($k)) { $doneKeys.Remove($k) } }
    foreach ($k in @($done.Keys)) { if ($Now - (Get-NexLong $done[$k]) -gt 90 * 86400) { $done.Remove($k) } }
    if ($state.Contains('discordWait') -and (Get-NexLong $state['discordWait']) -gt $Now) { return $out }
    $since = Get-NexLong $cfg.discordSince
    # Jitter pro Name (0-10 Min.), damit zwei Offiziere nicht gleichzeitig posten
    $jit = 0; foreach ($ch in ([string]$cfg.name).ToCharArray()) { $jit = ($jit * 31 + [int]$ch) % 600 }
    $changed = $false
    $webDp = @{} # Stand in der Webapp vor diesem Durchlauf (nur die Zahlen - die Eintraege koennen dieselben sein wie im neuen Stand)
    if ($null -ne $res.Web) { foreach ($w in $res.Web['sessions']) { $webDp[[string]$w['host'] + '|' + [string]$w['sid']] = Get-NexLong $w['dp'] } }
    foreach ($e in $target['sessions']) {
        $key = [string]$e['host'] + '|' + [string]$e['sid']
        $stop = Get-NexLong $e['stop']
        if ($stop -le 0) { continue }
        # schon gepostet (hier gemerkt): Merker auch in die Webapp bringen
        if ($done.Contains($key) -and (Get-NexLong $done[$key]) -ge $stop) {
            if ((Get-NexLong $e['dp']) -lt $stop) { $e['dp'] = $stop }
            if ($null -eq $e['dps'] -and $doneKeys.Contains($key)) { $e['dps'] = $doneKeys[$key] }
            if (-not $webDp.ContainsKey($key) -or $webDp[$key] -lt $stop) { $changed = $true }
            continue
        }
        if ((Get-NexLong $e['dp']) -ge $stop -or $stop -lt $since) { continue }
        # 1.5: schon einmal gepostet, dann wieder geoeffnet: nur die Aenderungen (oder nichts, wenn sich nichts geaendert hat)
        $nowKeys = Get-NexSessKeys $target (Get-NexLong $e['sid'])
        $corr = $null
        if ((Get-NexLong $e['dp']) -gt 0 -and $null -ne $e['dps']) {
            $corr = Get-NexKeyDiff @($e['dps']) $nowKeys
            if ($corr.Added.Count -eq 0 -and $corr.Removed.Count -eq 0) {
                $e['dp'] = $stop; $done[$key] = $stop; $doneKeys[$key] = $nowKeys; $changed = $true
                continue
            }
        }
        $isHost = ($cfg.name -and ([string]$cfg.name).Trim() -eq [string]$e['host'])
        $wait = 0; if (-not $isHost) { $wait = 1800 + $jit }
        if ($Now - $stop -lt $wait) { continue }
        # kurz vorher in der Webapp nachsehen: hat ein anderer Offizier inzwischen gepostet?
        try {
            $fresh = Get-NexWeb $cfg
            $already = $false
            if ($null -ne $fresh) { foreach ($w in $fresh['sessions']) { if (([string]$w['host'] + '|' + [string]$w['sid']) -eq $key -and (Get-NexLong $w['dp']) -ge $stop) { $already = $true } } }
            if ($already) {
                $e['dp'] = $stop
                foreach ($w in $fresh['sessions']) { if (([string]$w['host'] + '|' + [string]$w['sid']) -eq $key -and $null -ne $w['dps']) { $e['dps'] = $w['dps'] } }
                continue
            }
        } catch { }
        if ($null -ne $corr) { $msgs = New-NexDiscordCorrection $target $e $corr ([string]$cfg.webUrl) }
        else { $msgs = New-NexDiscordMessages $target $e ([string]$cfg.webUrl) }
        $r = Send-NexDiscordAll ([string]$cfg.discordUrl) $msgs
        if (-not $r.Ok) {
            $out.Error = $r.Message
            if ($r.Retry -gt 0) { $state['discordWait'] = $Now + $r.Retry } else { $state['discordWait'] = $Now + 600 }
            break
        }
        $done[$key] = $stop
        $doneKeys[$key] = $nowKeys
        $e['dp'] = $stop
        $e['dps'] = $nowKeys
        $changed = $true
        $out.Posted++
        $nm = [string]$e['name']; if (-not $nm) { $nm = 'Raid' }
        if ($null -ne $corr) { $out.Message = 'Discord: Korrektur zu „' + $nm + '“ gepostet.' }
        else { $out.Message = 'Discord: Zusammenfassung „' + $nm + '“ gepostet.' }
    }
    if ($changed) {
        try { [void](Push-NexExtras $cfg $null $null $target['sessions']) } catch { $out.Error = 'Discord-Merker nicht in der Webapp: ' + $_.Exception.Message }
    }
    # 1.6: woechentlicher Verfall (einmal fuer alle)
    if (-not $out.Error) {
        $p0 = $out.Posted; $m0 = $out.Message
        Invoke-NexDecayPost $ctx $target $Now $jit $out
        if ($p0 -gt 0 -and $out.Posted -gt $p0) { $out.Message = $m0 + ' ' + $out.Message }
    }
    return $out
}

# ---------------------------------------------------------------------------------------------
# 1.7: Gildenuebersicht und Meilensteine (NexLoot 0.29)
# Das Addon eines Offiziers merkt sich die Gildenliste (NexLootDB.rosters[Gilde]) und die Infos der Spieler
# (NexLootDB.minfo: Rolle, Talente, Berufe). Nach jedem Speichern im Spiel laedt die App die Liste hoch
# (nexloot_roster). Die Datenbank erkennt Level 40/45/60 und traegt jeden Meilenstein genau einmal ein
# (1.8.3: 40 = Dual-Spec fuer 50 Gold, 45 und 60 = Legacy-Punkte; bis 1.8.2 auch 25).
# Eine App mit Discord-Webhook holt neue Meilensteine ab (nexloot_ms_claim reserviert sie, damit nur einer
# postet) und postet sie; klappt das Posten nicht, gibt sie sie wieder frei (nexloot_ms_release).
# ---------------------------------------------------------------------------------------------
$script:NexClassDe = @{ WARRIOR = 'Krieger'; PALADIN = 'Paladin'; HUNTER = 'Jäger'; ROGUE = 'Schurke'; PRIEST = 'Priester'
    SHAMAN = 'Schamane'; MAGE = 'Magier'; WARLOCK = 'Hexenmeister'; DRUID = 'Druide'; DEATHKNIGHT = 'Todesritter'; MONK = 'Mönch'
    DEMONHUNTER = 'Dämonenjäger'; EVOKER = 'Rufer' }

# Welche Gildenliste? Die mit dem eingerichteten Gildennamen; gibt es nur eine, die (Kennung kann anders heissen)
function Select-NexRoster($L, [string] $Guild) {
    $out = @{ Name = ''; R = $null; Exact = $false; Names = @() }
    if ($null -eq $L) { return $out }
    $rs = $L['_rosters']
    if (-not ($rs -is [System.Collections.IDictionary]) -or $rs.Count -eq 0) { return $out }
    $out.Names = @($rs.Keys | ForEach-Object { [string]$_ })
    $want = ([string]$Guild).Trim().ToLowerInvariant()
    foreach ($k in $rs.Keys) {
        if (([string]$k).Trim().ToLowerInvariant() -eq $want -and $rs[$k] -is [System.Collections.IDictionary]) { $out.Name = [string]$k; $out.R = $rs[$k]; $out.Exact = $true; return $out }
    }
    if ($rs.Count -eq 1) { foreach ($k in $rs.Keys) { if ($rs[$k] -is [System.Collections.IDictionary]) { $out.Name = [string]$k; $out.R = $rs[$k] } } }
    return $out
}

# Mitglieder fuer nexloot_roster: Gildenliste + Infos der Spieler
function ConvertTo-NexRosterMembers($R, $Minfo) {
    $list = New-Object System.Collections.ArrayList
    $m = ConvertTo-NexMap (Get-NexField $R 'm')
    $mi = ConvertTo-NexMap $Minfo
    foreach ($n in (Get-NexSortedKeys $m)) {
        $e = $m[$n]
        if (-not ($e -is [System.Collections.IDictionary]) -or -not ([string]$n)) { continue }
        $x = New-Object System.Collections.Specialized.OrderedDictionary
        $x['n'] = [string]$n
        $x['l'] = Get-NexLong (Get-NexField $e 'l')
        foreach ($k in @('c', 'r')) { $v = Get-NexField $e $k; if ($v -is [string] -and $v -ne '') { $x[$k] = $v } }
        foreach ($k in @('ri', 'lo', 'lt')) { $v = Get-NexField $e $k; if ($null -ne $v -and (Test-NexNumber $v)) { $x[$k] = Get-NexLong $v } }
        if ((Get-NexField $e 'on') -eq $true) { $x['on'] = $true }
        $i = $null; if ($mi.Contains([string]$n)) { $i = $mi[[string]$n] }
        if ($i -is [System.Collections.IDictionary]) {
            foreach ($k in @('ro', 't', 'sp')) { $v = Get-NexField $i $k; if ($v -is [string] -and $v -ne '') { $x[$k] = $v } }
            $po = New-Object System.Collections.Specialized.OrderedDictionary
            $p = ConvertTo-NexMap (Get-NexField $i 'p')
            foreach ($k in (Get-NexSortedKeys $p)) { if ([string]$k -cmatch '^[A-Z]{2,3}$' -and (Test-NexNumber $p[$k])) { $po[[string]$k] = Get-NexLong $p[$k] } }
            $x['p'] = $po
            $x['ia'] = Get-NexLong (Get-NexField $i 'ia')
        }
        [void]$list.Add($x)
    }
    return , $list
}

function Test-NexMissingRpc([string] $Msg, [string] $Fn) {
    return ($Msg -match [regex]::Escape($Fn) -and $Msg -match 'find|exist|schema cache')
}

# Nach dem Abgleich: Gildenliste hochladen, wenn das Spiel eine neue gespeichert hat. $res = Ergebnis von Invoke-NexSync
function Invoke-NexRoster($ctx, $res, [long] $Now = 0) {
    $cfg = $ctx.cfg
    $state = $ctx.state
    $out = @{ Uploaded = $false; Members = 0; Milestones = 0; Message = ''; Error = ''; Info = '' }
    if ($Now -le 0) { $Now = Get-NexUnixNow }
    if ($null -eq $res -or $null -eq $res.Local) { return $out }
    $sel = Select-NexRoster $res.Local ([string]$cfg.guild)
    if ($null -eq $sel.R) {
        if ($sel.Names.Count -gt 1) {
            $key = ($sel.Names | Sort-Object) -join '|'
            if ([string]$state['rosterSkip'] -ne $key) { $out.Error = 'Gildenliste: im Spiel gibt es Listen von mehreren Gilden (' + ($sel.Names -join ', ') + '), keine heißt „' + $cfg.guild + '“ – nicht hochgeladen.' }
            $state['rosterSkip'] = $key
        }
        return $out
    }
    $R = $sel.R
    $at = Get-NexLong (Get-NexField $R 'at')
    if ($at -le 0 -or $at -le (Get-NexLong $state['rosterAt'])) { return $out }
    if ($state.Contains('rosterWait') -and (Get-NexLong $state['rosterWait']) -gt $Now) { return $out }
    $members = ConvertTo-NexRosterMembers $R $res.Local['_minfo']
    if ($members.Count -eq 0) { $state['rosterAt'] = $at; return $out }
    $full = ((Get-NexField $R 'full') -eq $true)
    $body = [ordered]@{ p_guild = $cfg.guild; p_members = $members; p_at = $at; p_full = $full; p_by = $cfg.name; p_secret = $cfg.password }
    try {
        $r = Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_roster' $body
    } catch {
        $msg = $_.Exception.Message
        if (Test-NexMissingRpc $msg 'nexloot_roster') {
            $out.Error = 'Gildenübersicht: In Supabase fehlt noch nexloot_gilde.sql (einmal im SQL Editor ausführen).'
            $state['rosterWait'] = $Now + 3600
        } else {
            $out.Error = 'Gildenliste nicht hochgeladen: ' + $msg
            $state['rosterWait'] = $Now + 300
        }
        return $out
    }
    $state['rosterAt'] = $at
    $state.Remove('rosterWait')
    $out.Uploaded = $true
    $out.Members = Get-NexLong $r['members']
    $out.Milestones = @($r['milestones']).Count
    $out.Message = 'Gildenliste hochgeladen (' + $out.Members + ' Mitglieder'
    if ($out.Milestones -gt 0) { $out.Message += ', ' + $out.Milestones + ' neue Meilensteine' }
    $out.Message += ').'
    if (-not $sel.Exact -and [string]$state['rosterGuild'] -ne $sel.Name) { $out.Info = 'Gildenliste der Gilde „' + $sel.Name + '“ (in der App eingerichtet: „' + $cfg.guild + '“).' }
    $state['rosterGuild'] = $sel.Name
    return $out
}

# 1.9: Rezepte hochladen (NexLoot 0.31). Nur Listen, die sich seit dem letzten Mal geaendert haben, und nur
# von Spielern, die in der Gildenliste stehen (Twinks in anderen Gilden bleiben draussen).
# state.recipesUp = { "Name|Beruf" = "Pruefsumme|at|Skill" }, state.rnamesUp = { Kennung = Name } (+ rnamesLang)
function Get-NexRecipeWork($L, $M, $Cache, [long] $Now) {
    $work = @{ Items = (New-Object System.Collections.ArrayList); Cur = (New-Object System.Collections.Specialized.OrderedDictionary) }
    $rc = ConvertTo-NexMap $L['_recipes']
    foreach ($n in (Get-NexSortedKeys $rc)) {
        if (-not $M.Contains([string]$n)) { continue }
        $profs = ConvertTo-NexMap $rc[$n]
        foreach ($p in (Get-NexSortedKeys $profs)) {
            $e = $profs[$p]
            if (-not ([string]$p -cmatch '^[A-Z]{2,3}$')) { continue }
            $key = [string]$n + '|' + [string]$p
            $ids = [string](Get-NexField $e 'l')
            $at = Get-NexLong (Get-NexField $e 'at')
            if (-not ($e -is [System.Collections.IDictionary]) -or $ids -cnotmatch '^[is]\d{1,9}(,[is]\d{1,9})*$' -or $at -le 0) {
                if ($Cache.Contains($key)) { $work.Cur[$key] = $Cache[$key] } # (unlesbar: so lassen, nicht als abgelegt melden)
                continue
            }
            $h = [string](Get-NexField $e 'h')
            $s = Get-NexLong (Get-NexField $e 's')
            $sig = $h + '|' + $at + '|' + $s
            $work.Cur[$key] = $sig
            if ([string]$Cache[$key] -cne $sig) {
                $x = [ordered]@{ n = [string]$n; p = [string]$p; at = $at; h = $h; l = $ids }
                if ($s -gt 0) { $x['s'] = $s }
                [void]$work.Items.Add($x)
            }
        }
    }
    # schon einmal hochgeladen, jetzt weg: Beruf abgelegt (nur bei Spielern, die noch in der Gilde sind)
    foreach ($key in @($Cache.Keys)) {
        if ($work.Cur.Contains([string]$key)) { continue }
        $parts = ([string]$key).Split('|')
        if ($parts.Count -ne 2 -or -not $M.Contains($parts[0])) { continue }
        [void]$work.Items.Add([ordered]@{ n = $parts[0]; p = $parts[1]; at = $Now; del = $true })
    }
    return $work
}

function Invoke-NexRecipes($ctx, $res, [long] $Now = 0) {
    $cfg = $ctx.cfg
    $state = $ctx.state
    $out = @{ Uploaded = $false; Lists = 0; Removed = 0; Names = 0; Message = ''; Error = '' }
    if ($Now -le 0) { $Now = Get-NexUnixNow }
    if ($null -eq $res -or $null -eq $res.Local) { return $out }
    $L = $res.Local
    if (-not ($L['_recipes'] -is [System.Collections.IDictionary])) { return $out } # (Addon vor 0.31 oder kein Offizier)
    if ($state.Contains('recipesWait') -and (Get-NexLong $state['recipesWait']) -gt $Now) { return $out }
    $sel = Select-NexRoster $L ([string]$cfg.guild)
    if ($null -eq $sel.R) { return $out } # (ohne Gildenliste ist unklar, wer in der Gilde ist)
    $M = ConvertTo-NexMap (Get-NexField $sel.R 'm')
    $cache = ConvertTo-NexMap $state['recipesUp']
    $work = Get-NexRecipeWork $L $M $cache $Now
    $lang = [string]$L['_rnLang']; if (-not $lang) { $lang = 'deDE' }
    $nc = ConvertTo-NexMap $state['rnamesUp']
    if ([string]$state['rnamesLang'] -cne $lang) { $nc = New-Object System.Collections.Specialized.OrderedDictionary }
    $names = New-Object System.Collections.ArrayList
    $rn = ConvertTo-NexMap $L['_rnames']
    foreach ($id in (Get-NexSortedKeys $rn)) {
        $v = $rn[$id]
        if ([string]$id -cmatch '^[is]\d{1,9}$' -and $v -is [string] -and $v.Trim() -ne '' -and [string]$nc[[string]$id] -cne $v) { [void]$names.Add(@([string]$id, $v)) }
    }
    if ($work.Items.Count -eq 0 -and $names.Count -eq 0) {
        if (-not $state.Contains('recipesUp')) { $state['recipesUp'] = $work.Cur }
        return $out
    }
    # in Stuecken: hoechstens 150 Listen bzw. 1500 Namen pro Aufruf
    $i = 0; $j = 0
    while ($i -lt $work.Items.Count -or $j -lt $names.Count) {
        $part = New-Object System.Collections.ArrayList
        while ($i -lt $work.Items.Count -and $part.Count -lt 150) { [void]$part.Add($work.Items[$i]); $i++ }
        $np = New-Object System.Collections.Specialized.OrderedDictionary
        while ($j -lt $names.Count -and $np.Count -lt 1500) { $np[$names[$j][0]] = $names[$j][1]; $j++ }
        $body = [ordered]@{ p_guild = $cfg.guild; p_items = $part; p_names = $np; p_lang = $lang; p_by = $cfg.name; p_secret = $cfg.password }
        try {
            [void](Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_recipes_put' $body)
        } catch {
            $msg = $_.Exception.Message
            if (Test-NexMissingRpc $msg 'nexloot_recipes_put') {
                $out.Error = 'Rezepte: In Supabase fehlt noch nexloot_rezepte.sql (einmal im SQL Editor ausführen).'
                $state['recipesWait'] = $Now + 3600
            } else {
                $out.Error = 'Rezepte nicht hochgeladen: ' + $msg
                $state['recipesWait'] = $Now + 300
            }
            break
        }
        # geschafft: diesen Teil merken
        foreach ($x in $part) {
            $key = $x['n'] + '|' + $x['p']
            if ($x.Contains('del')) { $cache.Remove($key); $out.Removed++ } else { $cache[$key] = $work.Cur[$key]; $out.Lists++ }
        }
        foreach ($k in $np.Keys) { $nc[$k] = $np[$k]; $out.Names++ }
        $state['recipesUp'] = $cache
        $state['rnamesUp'] = $nc
        $state['rnamesLang'] = $lang
        $state['recipesUpAt'] = $Now
    }
    if ($out.Lists -gt 0 -or $out.Removed -gt 0 -or $out.Names -gt 0) {
        $out.Uploaded = $true
        if (-not $out.Error) { $state.Remove('recipesWait') }
        $parts = @()
        if ($out.Lists -gt 0) { $parts += ([string]$out.Lists + ' Rezeptlisten') }
        if ($out.Removed -gt 0) { $parts += ([string]$out.Removed + ' abgelegte Berufe') }
        if ($out.Names -gt 0) { $parts += ([string]$out.Names + ' Rezeptnamen') }
        $out.Message = 'Rezepte hochgeladen (' + ($parts -join ', ') + ').'
    }
    return $out
}

# 1.10: Ausruestung hochladen (NexLoot 0.35). Nur Listen, die sich seit dem letzten Mal geaendert haben oder neu
# bestaetigt sind (hoechstens einmal am Tag), und nur von Spielern, die in der Gildenliste stehen.
# Namen in der Spielsprache des Offiziers: Items aus den Rezeptnamen (rnames "i123"), Verzauberungen aus enames ("e456").
# state.gearUp = { Name = "Pruefsumme|at|Tag" }, state.gnamesUp = { Kennung = Name } (+ gnamesLang)
$script:NexGearList = '^\d{1,2}:\d{1,9}:\d{1,7}:\d{1,4}:\d(:-?\d{1,7})?(,\d{1,2}:\d{1,9}:\d{1,7}:\d{1,4}:\d(:-?\d{1,7})?){0,18}$'
function Get-NexGearWork($L, $M, $Cache) {
    $work = @{ Items = (New-Object System.Collections.ArrayList); Cur = (New-Object System.Collections.Specialized.OrderedDictionary); Ids = (New-Object 'System.Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal)) }
    $gr = ConvertTo-NexMap $L['_gear']
    foreach ($n in (Get-NexSortedKeys $gr)) {
        if (-not $M.Contains([string]$n)) { continue }
        $e = $gr[$n]
        if (-not ($e -is [System.Collections.IDictionary])) { continue }
        $l = [string](Get-NexField $e 'l')
        $at = Get-NexLong (Get-NexField $e 'at')
        if ($l -cnotmatch $script:NexGearList -or $at -le 0) { continue }
        foreach ($tok in $l.Split(',')) {
            $f = $tok.Split(':')
            [void]$work.Ids.Add('i' + $f[1])
            if ($f[2] -ne '0') { [void]$work.Ids.Add('e' + $f[2]) }
        }
        $h = [string](Get-NexField $e 'h')
        $rt = Get-NexLong (Get-NexField $e 'rt')
        $sig = $h + '|' + $at + '|' + [long][math]::Floor($rt / 86400)
        $work.Cur[[string]$n] = $sig
        if ([string]$Cache[[string]$n] -cne $sig) {
            $x = [ordered]@{ n = [string]$n; at = $at; h = $h; l = $l }
            if ($rt -gt 0) { $x['v'] = $rt }
            [void]$work.Items.Add($x)
        }
    }
    return $work
}

function Invoke-NexGear($ctx, $res, [long] $Now = 0) {
    $cfg = $ctx.cfg
    $state = $ctx.state
    $out = @{ Uploaded = $false; Lists = 0; Names = 0; Message = ''; Error = '' }
    if ($Now -le 0) { $Now = Get-NexUnixNow }
    if ($null -eq $res -or $null -eq $res.Local) { return $out }
    $L = $res.Local
    if (-not ($L['_gear'] -is [System.Collections.IDictionary])) { return $out } # (Addon vor 0.35 oder kein Offizier)
    if ($state.Contains('gearWait') -and (Get-NexLong $state['gearWait']) -gt $Now) { return $out }
    $sel = Select-NexRoster $L ([string]$cfg.guild)
    if ($null -eq $sel.R) { return $out } # (ohne Gildenliste ist unklar, wer in der Gilde ist)
    $M = ConvertTo-NexMap (Get-NexField $sel.R 'm')
    $cache = ConvertTo-NexMap $state['gearUp']
    $work = Get-NexGearWork $L $M $cache
    $lang = [string]$L['_rnLang']; if (-not $lang) { $lang = 'deDE' }
    $nc = ConvertTo-NexMap $state['gnamesUp']
    if ([string]$state['gnamesLang'] -cne $lang) { $nc = New-Object System.Collections.Specialized.OrderedDictionary }
    $rn = ConvertTo-NexMap $L['_rnames']
    $en = ConvertTo-NexMap $L['_enames']
    $names = New-Object System.Collections.ArrayList
    foreach ($id in $work.Ids) {
        if ($id.StartsWith('i')) { $v = $rn[$id] } else { $v = $en[$id] }
        if ($v -is [string] -and $v.Trim() -ne '' -and [string]$nc[$id] -cne $v) { [void]$names.Add(@($id, $v)) }
    }
    if ($work.Items.Count -eq 0 -and $names.Count -eq 0) { return $out }
    # in Stuecken: hoechstens 100 Listen bzw. 1500 Namen pro Aufruf
    $i = 0; $j = 0
    while ($i -lt $work.Items.Count -or $j -lt $names.Count) {
        $part = New-Object System.Collections.ArrayList
        while ($i -lt $work.Items.Count -and $part.Count -lt 100) { [void]$part.Add($work.Items[$i]); $i++ }
        $np = New-Object System.Collections.Specialized.OrderedDictionary
        while ($j -lt $names.Count -and $np.Count -lt 1500) { $np[$names[$j][0]] = $names[$j][1]; $j++ }
        $body = [ordered]@{ p_guild = $cfg.guild; p_items = $part; p_names = $np; p_lang = $lang; p_by = $cfg.name; p_secret = $cfg.password }
        try {
            [void](Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_gear_put' $body)
        } catch {
            $msg = $_.Exception.Message
            if (Test-NexMissingRpc $msg 'nexloot_gear_put') {
                $out.Error = 'Ausrüstung: In Supabase fehlt noch nexloot_ausruestung.sql (einmal im SQL Editor ausführen).'
                $state['gearWait'] = $Now + 3600
            } else {
                $out.Error = 'Ausrüstung nicht hochgeladen: ' + $msg
                $state['gearWait'] = $Now + 300
            }
            break
        }
        # geschafft: diesen Teil merken
        foreach ($x in $part) { $cache[$x['n']] = $work.Cur[$x['n']]; $out.Lists++ }
        foreach ($k in $np.Keys) { $nc[$k] = $np[$k]; $out.Names++ }
        $state['gearUp'] = $cache
        $state['gnamesUp'] = $nc
        $state['gnamesLang'] = $lang
        $state['gearUpAt'] = $Now
    }
    if ($out.Lists -gt 0 -or $out.Names -gt 0) {
        $out.Uploaded = $true
        if (-not $out.Error) { $state.Remove('gearWait') }
        $parts = @()
        if ($out.Lists -gt 0) { $parts += ([string]$out.Lists + ' Spieler') }
        if ($out.Names -gt 0) { $parts += ([string]$out.Names + ' Namen') }
        $out.Message = 'Ausrüstung hochgeladen (' + ($parts -join ', ') + ').'
    }
    return $out
}

# Discord-Text fuer Meilensteine (eine Nachricht, oben die fruehesten)
function New-NexMilestoneMessages($Items, [string] $WebUrl = '') {
    $lines = New-Object System.Collections.ArrayList
    foreach ($x in (@($Items) | Sort-Object @{ Expression = { Get-NexLong $_['at'] } }, @{ Expression = { Get-NexLong $_['id'] } })) {
        $n = '**' + (ConvertTo-NexDiscordText ([string]$x['name'])) + '**'
        $c = [string]$x['class']; if ($script:NexClassDe.ContainsKey($c)) { $n += ' (' + $script:NexClassDe[$c] + ')' }
        $v = Get-NexLong $x['value']; $pl = Get-NexLong $x['place']
        if ($v -eq 60) {
            if ($pl -eq 1) { $l = (Get-NexEmoji 0x1F3C6) + ' ' + $n + ' ist **Level 60** – der erste 60er der Gilde! Legacy-Punkte verdient.' }
            elseif ($pl -ge 2 -and $pl -le 10) { $l = (Get-NexEmoji 0x1F3C6) + ' ' + $n + ' ist **Level 60** – Platz ' + $pl + ' in der Gilde. Legacy-Punkte verdient.' }
            else { $l = (Get-NexEmoji 0x1F3C6) + ' ' + $n + ' ist **Level 60** – Legacy-Punkte verdient!' }
        } elseif ($v -eq 45) {
            $l = (Get-NexEmoji 0x1F389) + ' ' + $n + ' hat **Level 45** erreicht – Legacy-Punkte verdient!'
        } elseif ($v -eq 40) {
            $l = (Get-NexEmoji 0x2694, 0xFE0F) + ' ' + $n + ' hat **Level 40** erreicht – ab jetzt geht Dual-Spec (50 Gold beim Lehrer).'
        } else {
            $l = (Get-NexEmoji 0x1F389) + ' ' + $n + ' hat **Level ' + $v + '** erreicht.'
        }
        [void]$lines.Add($l)
    }
    $embeds = New-Object System.Collections.ArrayList
    $parts = Split-NexLines $lines 3900
    for ($j = 0; $j -lt $parts.Count; $j++) {
        $em = [ordered]@{ description = $parts[$j]; color = 16765184 }
        if ($j -eq 0) {
            $em['title'] = (Get-NexEmoji 0x1F4E3) + ' Gilden-Meilensteine'
            if ($WebUrl -match '^https?://') { $em['url'] = $WebUrl.TrimEnd('/') + '/#gilde' }
        }
        [void]$embeds.Add($em)
    }
    if ($embeds.Count -gt 0) { $embeds[$embeds.Count - 1]['footer'] = [ordered]@{ text = 'NexLoot · Gildenübersicht in der Webapp' } }
    return ConvertTo-NexDiscordMsgList $embeds
}

# Neue Meilensteine abholen und posten (alle 5 Minuten oder gleich nach einem Upload mit neuen Meilensteinen)
function Invoke-NexMilestones($ctx, [long] $Now = 0, [switch] $Force) {
    $cfg = $ctx.cfg
    $state = $ctx.state
    $out = @{ Posted = 0; Message = ''; Error = '' }
    $url = [string]$cfg.msUrl; if (-not $url) { $url = [string]$cfg.discordUrl }
    if (-not $url -or -not $cfg.discordMs) { return $out }
    if ($Now -le 0) { $Now = Get-NexUnixNow }
    if ($state.Contains('msWait') -and (Get-NexLong $state['msWait']) -gt $Now) { return $out }
    if (-not $Force -and ($Now - (Get-NexLong $state['msCheck'])) -lt 300) { return $out }
    $state['msCheck'] = $Now
    # nur neue (seit Webhook bzw. Einschalten, hoechstens 2 Tage alt)
    $since = [math]::Max([math]::Max((Get-NexLong $cfg.discordSince), (Get-NexLong $cfg.msSince)), $Now - 2 * 86400)
    try {
        $list = Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_ms_claim' ([ordered]@{ p_guild = $cfg.guild; p_since = [long]$since; p_by = $cfg.name; p_secret = $cfg.password })
    } catch {
        $msg = $_.Exception.Message
        if (Test-NexMissingRpc $msg 'nexloot_ms_claim') { $out.Error = 'Meilensteine: In Supabase fehlt noch nexloot_gilde.sql (einmal im SQL Editor ausführen).'; $state['msWait'] = $Now + 3600 }
        else { $out.Error = 'Meilensteine: ' + $msg; $state['msWait'] = $Now + 300 }
        return $out
    }
    $items = @($list | Where-Object { $_ -is [System.Collections.IDictionary] })
    if ($items.Count -eq 0) { return $out }
    $r = Send-NexDiscordAll $url (New-NexMilestoneMessages $items ([string]$cfg.webUrl))
    if (-not $r.Ok) {
        $ids = New-Object System.Collections.ArrayList
        foreach ($x in $items) { [void]$ids.Add((Get-NexLong $x['id'])) }
        try { [void](Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_ms_release' ([ordered]@{ p_guild = $cfg.guild; p_ids = $ids; p_secret = $cfg.password })) } catch { }
        $out.Error = ([string]$r.Message).Replace($url, '(Webhook)')
        if ($r.Retry -gt 0) { $state['msWait'] = $Now + $r.Retry } else { $state['msWait'] = $Now + 600 }
        return $out
    }
    $out.Posted = $items.Count
    if ($items.Count -eq 1) { $out.Message = 'Discord: Meilenstein von ' + [string]$items[0]['name'] + ' (Level ' + (Get-NexLong $items[0]['value']) + ') gepostet.' }
    else { $out.Message = 'Discord: ' + $items.Count + ' Meilensteine gepostet.' }
    return $out
}

# ---------------------------------------------------------------------------------------------
# 1.8: Raid-Setups aus der Webapp - ins Spiel (WebData.lua, NexLoot 0.30) und nach Discord
# Ins Spiel: die veroeffentlichten Setups (nexloot_setups_live, hoechstens jede Minute). Das Addon eines Offiziers
# uebernimmt sie beim Einloggen bzw. /reload und verteilt sie an die Gilde.
# Discord: eine Nachricht pro Setup. Aendert ein Offizier das Setup, wird die Nachricht bearbeitet; wird es geloescht
# oder wieder Entwurf, wird sie entfernt. Die Datenbank sorgt dafuer, dass nur eine Companion-App postet.
# ---------------------------------------------------------------------------------------------
$script:NexPureDps = @{ MAGE = $true; WARLOCK = $true; ROGUE = $true; HUNTER = $true }

# Webhook-Kennung (die Zahl in der Adresse) - die Adresse selbst ist geheim, die Kennung nicht
function Get-NexHookId([string] $Url) {
    if ($Url -match '/api/webhooks/(\d+)/') { return $Matches[1] }
    return ''
}

function Get-NexSetupNames($v, [int] $Max) {
    $l = New-Object System.Collections.ArrayList
    foreach ($x in @($v)) {
        if ($x -is [string] -and $x.Trim() -ne '' -and $l.Count -lt $Max) { [void]$l.Add($x.Trim()) }
    }
    return , $l
}

# 1.12: Kategorien (Webapp 0.41, z. B. zwei getrennte Runs) -> Abschnitte der Gruppen wie in der Webapp: { g = erste Gruppe (ab 1), n = Name }.
# data.cats = [{ g: 0, n: "Gruppe 1" }, { g: 2, n: "Gruppe 2" }] (g ab 0); ungueltige/doppelte weg; Gruppen vor der ersten Kategorie: n = ''.
# Ohne Kategorien: leere Liste.
function Get-NexSetupCats($d, [int] $ng) {
    $out = New-Object System.Collections.ArrayList
    if (-not ($d -is [System.Collections.IDictionary]) -or -not ($d['cats'] -is [System.Collections.IList])) { return , $out }
    $seen = @{}
    foreach ($c in $d['cats']) {
        if (-not ($c -is [System.Collections.IDictionary]) -or -not (Test-NexNumber $c['g'])) { continue }
        $gd = [math]::Floor([double]$c['g'])
        if ($gd -lt 0 -or $gd -ge $ng) { continue }
        $g = [int]$gd
        if ($seen.ContainsKey($g)) { continue }
        $n = ''; if ($c['n'] -is [string]) { $n = ([string]$c['n']).Trim(); if ($n.Length -gt 40) { $n = $n.Substring(0, 40).Trim() } }
        $seen[$g] = $n
    }
    if ($seen.Count -eq 0) { return , $out }
    if (-not $seen.ContainsKey(0)) { $e = New-Object System.Collections.Specialized.OrderedDictionary; $e['g'] = [long]1; $e['n'] = ''; [void]$out.Add($e) }
    for ($i = 0; $i -lt $ng; $i++) {
        if (-not $seen.ContainsKey($i)) { continue }
        $e = New-Object System.Collections.Specialized.OrderedDictionary; $e['g'] = [long]($i + 1); $e['n'] = [string]$seen[$i]; [void]$out.Add($e)
    }
    return , $out
}

# 1.11: data.buffs = { ids, have, assign } -> fuers Addon eine Liste { id, m, ok, a = { { n, g = { 1, 2 }, t } } }
# ids: Must-haves der Gilde (m = true), have: was im Raid vorhanden ist (ok), assign: wer was macht - "Name", { n, g = Gruppen } oder { n, t = Ziel }
# (Seelenstein, Anregen, Seele der Macht). Einträge ohne Must-have kommen mit, wenn sie vorhanden oder zugeteilt sind (Übersicht „Im Raid“).
# 1.12: $NC = Zahl der Kategorien: dann oc = { vorhanden je Kategorie } (aus haveC) und hoechstens 5 Zuteilungen je Kategorie ($MaxA).
function ConvertTo-NexSetupBuffs($b, [int] $MaxA = 5, [int] $NC = 0) {
    $out = New-Object System.Collections.ArrayList
    if (-not ($b -is [System.Collections.IDictionary])) { return , $out }
    $have = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($x in @($b['have'])) { if ($x -is [string]) { [void]$have.Add($x) } }
    $must = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($x in @($b['ids'])) { if ($x -is [string]) { [void]$must.Add($x) } }
    $asg = $b['assign']
    $hc = $null # 1.12: je Kategorie, was dort vorhanden ist (nur wenn es genau zu den Kategorien passt)
    if ($NC -gt 0 -and $b['haveC'] -is [System.Collections.IList] -and $b['haveC'].Count -eq $NC) {
        $hc = New-Object System.Collections.ArrayList
        foreach ($l in $b['haveC']) {
            $hs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
            foreach ($x in @($l)) { if ($x -is [string]) { [void]$hs.Add($x) } }
            [void]$hc.Add($hs)
        }
    }
    $order = New-Object System.Collections.ArrayList
    foreach ($x in (@($b['ids']) + @($b['have']))) { if ($x -is [string] -and -not $order.Contains($x)) { [void]$order.Add($x) } }
    if ($asg -is [System.Collections.IDictionary]) { foreach ($k in @($asg.Keys)) { if ($k -is [string] -and -not $order.Contains($k)) { [void]$order.Add($k) } } }
    foreach ($id in $order) {
        if ($id -cnotmatch '^[a-z0-9]{1,16}$') { continue }
        if ($out.Count -ge 60) { break }
        $al = New-Object System.Collections.ArrayList
        if ($asg -is [System.Collections.IDictionary] -and $asg.Contains($id) -and $asg[$id] -is [System.Collections.IList]) {
            foreach ($x in $asg[$id]) {
                if ($al.Count -ge $MaxA) { break }
                $n = $null; $g = $null; $t = $null
                if ($x -is [string]) { $n = $x }
                elseif ($x -is [System.Collections.IDictionary] -and $x['n'] -is [string]) { $n = [string]$x['n']; $g = $x['g']; if ($x['t'] -is [string]) { $t = ([string]$x['t']).Trim() } }
                if ($null -eq $n -or $n.Trim() -eq '' -or $n.Length -gt 64) { continue }
                $a = New-Object System.Collections.Specialized.OrderedDictionary
                $a['n'] = $n.Trim()
                $gl = New-Object System.Collections.ArrayList
                foreach ($v in @($g)) {
                    if ((Test-NexNumber $v) -and [double]$v -ge 1 -and [double]$v -le 8 -and [math]::Floor([double]$v) -eq [double]$v -and -not $gl.Contains([long]$v)) { [void]$gl.Add([long]$v) }
                }
                if ($gl.Count -gt 0) { $a['g'] = $gl }
                if ($t -and $t.Length -le 64) { $a['t'] = $t }
                [void]$al.Add($a)
            }
        }
        if (-not $must.Contains($id) -and -not $have.Contains($id) -and $al.Count -eq 0) { continue }
        $e = New-Object System.Collections.Specialized.OrderedDictionary
        $e['id'] = $id
        if ($must.Contains($id)) { $e['m'] = $true }
        $e['ok'] = $have.Contains($id)
        if ($null -ne $hc) {
            $oc = New-Object System.Collections.ArrayList
            foreach ($hs in $hc) { [void]$oc.Add($hs.Contains($id)) }
            $e['oc'] = $oc
        }
        if ($al.Count -gt 0) { $e['a'] = $al }
        [void]$out.Add($e)
    }
    return , $out
}

# Antwort von nexloot_setups_live -> was in WebData.lua steht (setups = { at, h, list, people })
function ConvertTo-NexSetupsFeed($f) {
    $o = New-Object System.Collections.Specialized.OrderedDictionary
    $o['at'] = Get-NexLong $f['at']
    $o['h'] = [string]$f['h']
    $o['lvl'] = 3 # 1.12: Stand mit Kategorien (NexLoot ab 0.41 nimmt ihn lieber als einen aelteren ohne)
    $list = New-Object System.Collections.ArrayList
    foreach ($s in @($f['setups'])) {
        if (-not ($s -is [System.Collections.IDictionary])) { continue }
        $e = New-Object System.Collections.Specialized.OrderedDictionary
        $e['id'] = Get-NexLong $s['id']; $e['rev'] = Get-NexLong $s['rev']; $e['size'] = Get-NexLong $s['size']
        $e['title'] = [string]$s['title']
        if ((Get-NexLong $s['starts_at']) -gt 0) { $e['starts'] = Get-NexLong $s['starts_at'] }
        if ($s['by']) { $e['by'] = [string]$s['by'] }
        $d = $s['data']
        $g = New-Object System.Collections.ArrayList
        if ($d -is [System.Collections.IDictionary]) {
            foreach ($grp in @($d['groups'])) { if ($g.Count -lt 8) { [void]$g.Add((Get-NexSetupNames $grp 5)) } }
            $e['bench'] = Get-NexSetupNames $d['bench'] 100
            $e['out'] = Get-NexSetupNames $d['out'] 200
            # 1.12: Kategorien (Webapp 0.41) - jede ist ein eigener Run; NexLoot ab 0.41 laedt ein und teilt ein je Kategorie
            $ng = [int][math]::Max(1, [math]::Min(8, [math]::Round((Get-NexLong $s['size']) / 5)))
            $cats = Get-NexSetupCats $d $ng
            if ($cats.Count -gt 0) { $e['cats'] = $cats }
            # 1.11: Must-haves und Zuteilungen (Webapp 0.39) - NexLoot ab 0.39 zeigt sie auf der Seite "Raid-Setup"
            $bf = ConvertTo-NexSetupBuffs $d['buffs'] ([int][math]::Min(40, 5 * [math]::Max(1, $cats.Count))) $cats.Count
            if ($bf.Count -gt 0) { $e['bf'] = $bf }
        }
        $e['g'] = $g
        [void]$list.Add($e)
    }
    $o['list'] = $list
    $pp = New-Object System.Collections.Specialized.OrderedDictionary
    $people = $f['people']
    if ($people -is [System.Collections.IDictionary]) {
        foreach ($n in $people.Keys) {
            $p = $people[$n]
            if ($p -is [System.Collections.IDictionary]) { $pp[[string]$n] = ([string]$p['c']) + ':' + ([string]$p['r']) }
        }
    }
    $o['people'] = $pp
    return $o
}

# Setups fuer das Spiel holen (hoechstens jede Minute; fehlt nexloot_konten.sql: eine Stunde Pause)
function Update-NexSetupsFeed($ctx, [long] $Now = 0) {
    $cfg = $ctx.cfg
    $state = $ctx.state
    if ($Now -le 0) { $Now = Get-NexUnixNow }
    if ($state.Contains('setupsWait') -and (Get-NexLong $state['setupsWait']) -gt $Now) { return '' }
    if (($Now - (Get-NexLong $state['setupsCheck'])) -lt 60) { return '' }
    $state['setupsCheck'] = $Now
    try {
        $f = Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_setups_live' ([ordered]@{ p_guild = $cfg.guild })
    } catch {
        $msg = $_.Exception.Message
        if (Test-NexMissingRpc $msg 'nexloot_setups_live') { $state['setupsWait'] = $Now + 3600 } else { $state['setupsWait'] = $Now + 300 }
        return $msg
    }
    $state.Remove('setupsWait')
    if ($f -is [System.Collections.IDictionary] -and (Get-NexLong $f['at']) -gt 0) { $state['setupsFeed'] = ConvertTo-NexSetupsFeed $f }
    return ''
}

# Rolle eines Spielers (T/H/D) - ohne Angabe zaehlen reine Schadensklassen als Schaden (wie die Webapp)
function Get-NexSetupRole($people, [string] $Name) {
    $p = $null; if ($people -is [System.Collections.IDictionary] -and $people.Contains($Name)) { $p = $people[$Name] }
    if ($null -eq $p) { return '' }
    $r = [string]$p['r']; if ($r -in @('T', 'H', 'D')) { return $r }
    if ($script:NexPureDps.ContainsKey([string]$p['c'])) { return 'D' }
    return ''
}

function Get-NexSetupClass($people, [string] $Name) {
    if ($people -is [System.Collections.IDictionary] -and $people.Contains($Name) -and $people[$Name] -is [System.Collections.IDictionary]) { return [string]$people[$Name]['c'] }
    return ''
}
function Get-NexClassName([string] $Class) {
    if ($script:NexClassDe.ContainsKey($Class)) { return $script:NexClassDe[$Class] }
    return $Class
}

function Get-NexRoleEmoji([string] $Role) {
    switch ($Role) {
        'T' { return (Get-NexEmoji 0x1F6E1, 0xFE0F) }
        'H' { return (Get-NexEmoji 0x1F49A) }
        'D' { return (Get-NexEmoji 0x2694, 0xFE0F) }
    }
    return (Get-NexEmoji 0x25AB, 0xFE0F)
}

# 1.8.2: Klassen-Symbole (Discord-Emojis, in der Webapp unter Verwaltung eingetragen) - nur gueltige Codes bekannter Klassen
function Get-NexClassEmojis($Map) {
    $out = @{}
    if (-not ($Map -is [System.Collections.IDictionary])) { return $out }
    foreach ($k in @($Map.Keys)) {
        $v = ([string]$Map[$k]).Trim()
        if ($script:NexClassDe.ContainsKey([string]$k) -and $v -match '^<a?:[A-Za-z0-9_]{2,32}:\d{15,25}>$') { $out[[string]$k] = $v }
    }
    return $out
}

# Namen fuer ein Feld (hoechstens ~1000 Zeichen: Discord erlaubt 1024)
function Join-NexSetupNames($Names, [string] $Sep = ', ', [int] $Max = 1000) {
    $out = ''
    $list = @($Names)
    for ($i = 0; $i -lt $list.Count; $i++) {
        $add = ConvertTo-NexDiscordText ([string]$list[$i])
        if ($out) { $add = $Sep + $add }
        $tail = ''; if ($i -lt $list.Count - 1) { $tail = ' … und ' + ($list.Count - $i - 1) + ' weitere' }
        if (($out.Length + $add.Length + $tail.Length) -gt $Max) { return $out + ' … und ' + ($list.Count - $i) + ' weitere' }
        $out += $add
    }
    return $out
}

# Discord-Nachricht zu einem Setup: Titel, Termin (Discord zeigt ihn jedem in seiner Zeitzone), Zaehler, Gruppen, Ersatzbank
# Discord-Nachricht zu einem Setup (1.8.1: wie bei Raid-Helper - Gruppe fuer Gruppe untereinander, ein Spieler pro Zeile).
# $Ids = Charakter -> Discord-Konto (aus der Webapp); $Ping = die Spieler aus Gruppen und Ersatzbank erwaehnen (@Name)
# $Emojis (1.8.2) = Klasse -> Discord-Emoji: dann steht vorn das Klassen-Symbol und hinten nur bei Tank und Heiler die Rolle
# 1.12: mit Kategorien (Webapp 0.41) eine Ueberschrift je Kategorie (Spieler / Plaetze, Rollen); Gruppen zaehlen durchgehend (wie Raid-Helper)
function New-NexSetupMessage($Job, $People, [string] $WebUrl = '', $Ids = $null, [bool] $Ping = $false, $Emojis = $null) {
    $d = $Job['data']; if (-not ($d -is [System.Collections.IDictionary])) { $d = @{} }
    $emo = Get-NexClassEmojis $Emojis
    $size = Get-NexLong $Job['size'] 20
    $ng = [int][math]::Max(1, [math]::Min(8, [math]::Round($size / 5)))
    $groups = @($d['groups'])
    $cnt = @{ T = 0; H = 0; D = 0; '' = 0 }; $n = 0
    $cls = @{}
    $glist = New-Object System.Collections.ArrayList   # pro Gruppe mit Spielern: @(Nummer, @(@(Name, Rolle, Klasse), ...), Kategorie)
    $cats = Get-NexSetupCats $d $ng
    $cof = @{}                                          # Gruppe (ab 0) -> Kategorie (ab 0)
    for ($k = 0; $k -lt $cats.Count; $k++) {
        $to = $ng; if ($k + 1 -lt $cats.Count) { $to = [int]$cats[$k + 1]['g'] - 1 }
        for ($i = [int]$cats[$k]['g'] - 1; $i -lt $to; $i++) { $cof[$i] = $k }
    }
    $ccnt = @{}                                         # je Kategorie: @{ n; T; H; D; '' }
    $ment = New-Object System.Collections.ArrayList
    $mentSeen = @{}
    $addMention = {
        param([string] $name)
        if (-not $Ping -or -not ($Ids -is [System.Collections.IDictionary]) -or -not $Ids.Contains($name)) { return }
        $id = [string]$Ids[$name]
        if ($id -match '^\d{5,25}$' -and -not $mentSeen.ContainsKey($id) -and $ment.Count -lt 80) { $mentSeen[$id] = $true; [void]$ment.Add($id) }
    }
    for ($i = 0; $i -lt $ng; $i++) {
        $g = New-Object System.Collections.ArrayList; if ($i -lt $groups.Count) { $g = Get-NexSetupNames $groups[$i] 5 } # (ArrayList, nicht in @() packen)
        if ($g.Count -eq 0) { continue }
        $rows = New-Object System.Collections.ArrayList
        $k = -1; $num = $i + 1
        if ($cof.ContainsKey($i)) { $k = $cof[$i]; if (-not $ccnt.ContainsKey($k)) { $ccnt[$k] = @{ n = 0; T = 0; H = 0; D = 0; '' = 0 } } }
        foreach ($name in $g) {
            $r = Get-NexSetupRole $People $name
            $cnt[$r]++; $n++
            if ($k -ge 0) { $ccnt[$k][$r]++; $ccnt[$k]['n']++ }
            $c = Get-NexSetupClass $People $name
            if ($c) { $cls[$c] = 1 + [int]$cls[$c] }
            [void]$rows.Add(@($name, $r, $c))
            & $addMention $name
        }
        [void]$glist.Add(@($num, $rows, $k))
    }
    # Gruppe fuer Gruppe, ein Spieler pro Zeile: mit Klassen-Symbol vorn (und Tank/Heiler hinten), sonst die Rolle vorn
    $fmt = {
        param([bool] $useEmo)
        $bl = New-Object System.Collections.ArrayList
        $lastK = -1
        foreach ($gr in $glist) {
            $lines = New-Object System.Collections.ArrayList
            $k = [int]$gr[2]
            if ($k -ge 0 -and $k -ne $lastK) { # 1.12: Ueberschrift der Kategorie (ohne Namen: nur die Zahlen)
                $lastK = $k; $cc0 = $ccnt[$k]
                $to = $ng; if ($k + 1 -lt $cats.Count) { $to = [int]$cats[$k + 1]['g'] - 1 }
                $head = ''; $cn = [string]$cats[$k]['n']; if ($cn) { $head = '__**' + (ConvertTo-NexDiscordText $cn) + '**__  ·  ' }
                $head += '**' + $cc0['n'] + ' / ' + (($to - ([int]$cats[$k]['g'] - 1)) * 5) + '**  ·  ' + (Get-NexRoleEmoji 'T') + ' ' + $cc0['T'] + '  ' +
                    (Get-NexRoleEmoji 'H') + ' ' + $cc0['H'] + '  ' + (Get-NexRoleEmoji 'D') + ' ' + $cc0['D']
                if ($cc0[''] -gt 0) { $head += '  ' + (Get-NexRoleEmoji '') + ' ' + $cc0[''] }
                [void]$lines.Add($head)
            }
            [void]$lines.Add('**Gruppe ' + $gr[0] + ':**')
            foreach ($x in $gr[1]) {
                $nm = ConvertTo-NexDiscordText ([string]$x[0]); $rr = [string]$x[1]; $cc = [string]$x[2]
                if ($useEmo -and $cc -and $emo.ContainsKey($cc)) {
                    $line = $emo[$cc] + ' ' + $nm
                    if ($rr -eq 'T' -or $rr -eq 'H') { $line += ' ' + (Get-NexRoleEmoji $rr) }
                } else {
                    $line = (Get-NexRoleEmoji $rr) + ' ' + $nm
                }
                [void]$lines.Add($line)
            }
            [void]$bl.Add($lines -join "`n")
        }
        return ($bl -join "`n`n")
    }
    $gtext = & $fmt $true
    if ($emo.Count -gt 0 -and $gtext.Length -gt 3300) { $gtext = & $fmt $false } # sehr lange Namen: ohne Klassen-Symbole, damit alle Gruppen passen
    $bench = Get-NexSetupNames $d['bench'] 100
    $outl = Get-NexSetupNames $d['out'] 200
    foreach ($name in $bench) { & $addMention $name }
    $top = New-Object System.Collections.ArrayList
    $t = Get-NexLong $Job['starts_at']
    if ($t -gt 0) { [void]$top.Add((Get-NexEmoji 0x1F5D3, 0xFE0F) + ' <t:' + $t + ':F> (<t:' + $t + ':R>)') }
    $c = '**' + $n + ' / ' + $size + '**  ·  ' + (Get-NexRoleEmoji 'T') + ' ' + $cnt['T'] + ' Tanks  ·  ' + (Get-NexRoleEmoji 'H') + ' ' + $cnt['H'] + ' Heiler  ·  ' +
        (Get-NexRoleEmoji 'D') + ' ' + $cnt['D'] + ' Schaden'
    if ($cnt[''] -gt 0) { $c += '  ·  ' + (Get-NexRoleEmoji '') + ' ' + $cnt[''] + ' ohne Angabe' }
    [void]$top.Add($c)
    if ($cls.Count -gt 0) {
        $cl = @($cls.Keys | Sort-Object @{ Expression = { $cls[$_] }; Descending = $true }, @{ Expression = { Get-NexClassName $_ } })
        [void]$top.Add((($cl | ForEach-Object { if ($emo.ContainsKey($_)) { $emo[$_] + ' ' + $cls[$_] } else { (Get-NexClassName $_) + ' ' + $cls[$_] } }) -join ' · '))
    }
    $desc = ($top -join "`n")
    if ($glist.Count -gt 0) { $desc += "`n`n" + $gtext } else { $desc += "`n`n" + 'Noch niemand eingeteilt.' }
    # Ersatzbank und "nicht dabei": was in die Beschreibung passt (hoechstens 4096 Zeichen)
    $room = 4000 - $desc.Length
    if ($bench.Count -gt 0 -and $room -gt 80) {
        $x = "`n`n**Ersatzbank (" + $bench.Count + '):** ' + (Join-NexSetupNames $bench ', ' ([math]::Min(900, [math]::Floor($room / 2))))
        $desc += $x; $room -= $x.Length
    }
    if ($outl.Count -gt 0 -and $room -gt 80) {
        $desc += "`n" + '**Nicht dabei (' + $outl.Count + '):** ' + (Join-NexSetupNames $outl ', ' ([math]::Min(900, $room - 40)))
    }
    if ($desc.Length -gt 4090) { $desc = $desc.Substring(0, 4080).TrimEnd() + ' …' } # (Discord: hoechstens 4096 Zeichen)
    $title = [string]$Job['title']; if ($title.Length -gt 200) { $title = $title.Substring(0, 200) }
    $em = [ordered]@{ title = (ConvertTo-NexDiscordText $title); description = $desc; color = 3378418 }
    if ($WebUrl -match '^https?://') { $em['url'] = $WebUrl.TrimEnd('/') + '/#raids' }
    $ft = 'NexLoot'
    if ($Job['by']) { $ft = 'Geplant von ' + [string]$Job['by'] + ' · NexLoot' }
    $em['footer'] = [ordered]@{ text = $ft }
    $at = Get-NexLong $Job['at']
    if ($at -gt 0) { $em['timestamp'] = ([DateTime]'1970-01-01').AddSeconds([double]$at).ToString('yyyy-MM-ddTHH:mm:ss', $script:NexInv) + '.000Z' }
    $list = New-Object System.Collections.ArrayList
    [void]$list.Add($em)
    $users = New-Object System.Collections.ArrayList
    foreach ($id in $ment) { [void]$users.Add($id) }
    # content immer mitschicken (auch leer): beim Bearbeiten verschwinden so alte Erwaehnungen
    $content = (($ment | ForEach-Object { '<@' + $_ + '>' }) -join ' ')
    return [ordered]@{ username = 'NexLoot'; content = $content; embeds = $list
        allowed_mentions = [ordered]@{ parse = (New-Object System.Collections.ArrayList); users = $users } }
}

# Discord-Webhook: posten (mit ?wait=true, damit wir die Nachricht kennen), bearbeiten (PATCH), entfernen (DELETE)
# Rueckgabe: @{ Ok; Id; Gone (Nachricht gibt es nicht mehr); Retry; Message } - ohne die Adresse
function Invoke-NexWebhook([string] $Url, [string] $Method, [string] $MsgId, $Payload) {
    $r = @{ Ok = $false; Id = ''; Gone = $false; Retry = 0; Message = '' }
    if (-not $Url) { $r.Message = 'kein Webhook eingetragen'; return $r }
    $u = $Url
    if ($MsgId) { $u = $Url.TrimEnd('/') + '/messages/' + $MsgId } else { $u = $Url + '?wait=true' }
    $params = @{ Uri = $u; Method = $Method; TimeoutSec = 20; UseBasicParsing = $true }
    if ($null -ne $Payload) { $params['Body'] = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-NexJson $Payload)); $params['ContentType'] = 'application/json; charset=utf-8' }
    try {
        $resp = Invoke-WebRequest @params
        $r.Ok = $true
        if ($Method -ne 'DELETE') {
            try {
                $j = ConvertFrom-NexJson ([System.Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray()))
                if ($j -is [System.Collections.IDictionary] -and $j['id']) { $r.Id = [string]$j['id'] }
            } catch { }
        }
        if (-not $r.Id -and $MsgId) { $r.Id = $MsgId }
        return $r
    } catch {
        $code = 0
        try { $code = [int]$_.Exception.Response.StatusCode } catch { }
        $msg = Get-NexErrorText $_
        if ($code -eq 429) {
            $r.Retry = 5
            try { $j = ConvertFrom-NexJson $_.ErrorDetails.Message; if ($j['retry_after']) { $r.Retry = [math]::Ceiling([double]$j['retry_after']) } } catch { }
            $r.Message = 'Discord: zu viele Nachrichten, gleich noch einmal'
        } elseif ($code -eq 404 -and $MsgId -and $msg -match 'Unknown Message|10008') {
            $r.Gone = $true; $r.Message = 'Discord: Nachricht gibt es nicht mehr'
        } elseif ($code -eq 404 -or $code -eq 401) {
            $r.Message = 'Discord: Webhook gibt es nicht mehr (in Discord gelöscht?) – bitte in den Einstellungen neu eintragen'
        } else {
            $r.Message = 'Discord: ' + $msg
        }
        $r.Message = $r.Message.Replace($Url, '(Webhook)')
        return $r
    }
}

# Neue/geaenderte/geloeschte Setups nach Discord (hoechstens jede Minute)
function Invoke-NexSetupPosts($ctx, [long] $Now = 0, [switch] $Force) {
    $cfg = $ctx.cfg
    $state = $ctx.state
    $out = @{ Posted = 0; Edited = 0; Removed = 0; Message = ''; Error = ''; Info = '' }
    $url = [string]$cfg.setupUrl; if (-not $url) { $url = [string]$cfg.discordUrl }
    if (-not $url -or -not $cfg.discordSetups) { return $out }
    if ($Now -le 0) { $Now = Get-NexUnixNow }
    if ($state.Contains('dsWait') -and (Get-NexLong $state['dsWait']) -gt $Now) { return $out }
    if (-not $Force -and ($Now - (Get-NexLong $state['dsCheck'])) -lt 60) { return $out }
    $state['dsCheck'] = $Now
    $hook = Get-NexHookId $url
    try {
        $r = Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_setup_claim' ([ordered]@{ p_guild = $cfg.guild; p_hook = $hook; p_by = $cfg.name; p_secret = $cfg.password })
    } catch {
        $msg = $_.Exception.Message
        if (Test-NexMissingRpc $msg 'nexloot_setup_claim') { $out.Error = 'Raid-Setups: In Supabase fehlt noch die neue nexloot_konten.sql (einmal im SQL Editor ausführen).'; $state['dsWait'] = $Now + 3600 }
        else { $out.Error = 'Raid-Setups: ' + $msg; $state['dsWait'] = $Now + 300 }
        return $out
    }
    $state.Remove('dsWait')
    $people = $r['people']
    $names = New-Object System.Collections.ArrayList
    foreach ($j in @($r['jobs'])) {
        if (-not ($j -is [System.Collections.IDictionary])) { continue }
        $id = Get-NexLong $j['id']; $rev = Get-NexLong $j['rev']; $msgId = [string]$j['msg']; $own = ($msgId -and [string]$j['hook'] -eq $hook)
        $title = [string]$j['title']
        if ([string]$j['status'] -ne 'published') {
            $res = @{ Ok = $true; Gone = $false }
            if ($own) { $res = Invoke-NexWebhook $url 'DELETE' $msgId $null }
            elseif ($msgId) { $out.Info = 'Raid-Setup „' + $title + '“: die alte Discord-Nachricht kam von einem anderen Webhook und muss in Discord von Hand gelöscht werden.' }
            if ($res.Ok -or $res.Gone) {
                [void](Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_setup_done' ([ordered]@{ p_guild = $cfg.guild; p_id = $id; p_rev = $rev; p_msg = $null; p_hook = $null; p_by = $cfg.name; p_secret = $cfg.password }))
                if ($msgId) { $out.Removed++; [void]$names.Add('„' + $title + '“ entfernt') }
                continue
            }
        } else {
            $payload = New-NexSetupMessage $j $people ([string]$cfg.webUrl) $r['ids'] ([bool]$cfg.discordSetupPing) $r['emojis']
            $res = $null; $edit = $false
            if ($own) { $res = Invoke-NexWebhook $url 'PATCH' $msgId $payload; $edit = $true; if ($res.Gone) { $res = $null; $edit = $false } }
            if ($null -eq $res) { $res = Invoke-NexWebhook $url 'POST' '' $payload }
            if ($res.Ok -and $res.Id -match '^\d{1,25}$') {
                [void](Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_setup_done' ([ordered]@{ p_guild = $cfg.guild; p_id = $id; p_rev = $rev; p_msg = $res.Id; p_hook = $hook; p_by = $cfg.name; p_secret = $cfg.password }))
                if ($edit) { $out.Edited++; [void]$names.Add('„' + $title + '“ aktualisiert') } else { $out.Posted++; [void]$names.Add('„' + $title + '“ gepostet') }
                if ($msgId -and -not $own) { $out.Info = 'Raid-Setup „' + $title + '“: die alte Discord-Nachricht kam von einem anderen Webhook und bleibt stehen (in Discord von Hand löschen).' }
                continue
            }
            if ($res.Ok) { $res.Message = 'Discord: keine Nachrichten-Kennung zurückbekommen' }
        }
        # hat nicht geklappt: Reservierung aufheben, spaeter noch einmal
        try { [void](Invoke-NexHttp $cfg 'POST' '/rest/v1/rpc/nexloot_setup_release' ([ordered]@{ p_guild = $cfg.guild; p_id = $id; p_secret = $cfg.password })) } catch { }
        $out.Error = ([string]$res.Message).Replace($url, '(Webhook)')
        if ($res.Retry -gt 0) { $state['dsWait'] = $Now + $res.Retry } else { $state['dsWait'] = $Now + 300 }
        break
    }
    if ($names.Count -gt 0) { $out.Message = 'Discord: Raid-Setup ' + ($names -join ', ') + '.' }
    return $out
}

# ---------------------------------------------------------------------------------------------
# 1.6: Sicherung per Mail - jeden Abend ein SQL-Dump als Anhang (erst CREATE TABLE, dann der Stand).
# Nur der Companion, bei dem "Sicherung per Mail" eingerichtet ist, schickt sie. Das Mail-Passwort
# (bei Gmail ein App-Passwort) steht nur verschluesselt in config.json und nie im Protokoll.
# ---------------------------------------------------------------------------------------------
$script:NexDumpSchema = @'
create table if not exists public.nexloot_state (
  guild       text primary key,
  rev         bigint      not null default 0,
  data        jsonb       not null default '{}'::jsonb,
  updated_at  timestamptz not null default now(),
  updated_by  text
);
alter table public.nexloot_state enable row level security;
drop policy if exists "nexloot lesen" on public.nexloot_state;
create policy "nexloot lesen" on public.nexloot_state for select to anon, authenticated using (true);
grant select on public.nexloot_state to anon, authenticated;
revoke insert, update, delete on public.nexloot_state from anon, authenticated;
'@

function ConvertTo-NexSqlText($v) {
    if ($null -eq $v -or [string]$v -eq '') { return 'null' }
    return "'" + ([string]$v).Replace("'", "''") + "'"
}

# Alle Zeilen der Tabelle nexloot_state (die darf jeder lesen - die Webapp tut es auch)
function Get-NexStateRows($cfg) {
    $rows = Invoke-NexHttp $cfg 'GET' '/rest/v1/nexloot_state?select=guild,rev,data,updated_at,updated_by&order=guild.asc' $null
    $list = New-Object System.Collections.ArrayList
    foreach ($r in @($rows)) { if ($r -is [System.Collections.IDictionary] -and $r['guild']) { [void]$list.Add($r) } }
    return , $list
}

function New-NexSqlDump($Rows, [DateTime] $When, [string] $By = '', [string] $Version = '') {
    $nl = "`n"
    $sb = New-Object System.Text.StringBuilder
    $app = 'NexLoot Companion-App'; if ($Version) { $app += ' ' + $Version }
    $byTxt = ''; if ($By) { $byTxt = ' (' + $By + ')' }
    [void]$sb.Append('-- =====================================================================' + $nl)
    [void]$sb.Append('-- NexLoot – Sicherung der Datenbank (SQL-Dump)' + $nl)
    [void]$sb.Append('-- Erstellt: ' + $When.ToString('dd.MM.yyyy HH:mm', $script:NexInv) + ' von der ' + $app + $byTxt + $nl)
    foreach ($r in $Rows) {
        $st = ConvertTo-NexState $r['data'] (Get-NexLong $r['rev'])
        $info = '-- Gilde ' + [string]$r['guild'] + ': Stand ' + (Get-NexLong $r['rev'])
        if ($null -ne $st) { $info += ', ' + $st['coins'].Count + ' Spieler, ' + $st['history'].Count + ' Einträge in der Historie, ' + $st['sessions'].Count + ' Sessions' }
        [void]$sb.Append($info + $nl)
    }
    [void]$sb.Append('--' + $nl)
    [void]$sb.Append('-- Zurückspielen: Supabase → SQL Editor → den ganzen Inhalt dieser Datei einfügen → Run.' + $nl)
    [void]$sb.Append('--   1. Legt die Tabelle nexloot_state an, falls sie fehlt (create table if not exists).' + $nl)
    [void]$sb.Append('--   2. Schreibt den gesicherten Stand hinein (ersetzt den Stand der Gilde).' + $nl)
    [void]$sb.Append('-- Bei einer ganz neuen Datenbank vorher nexloot.sql und nexloot_verfall.sql ausführen' + $nl)
    [void]$sb.Append('-- (Funktionen, Schreib-Passwort, Verfall). Danach gleichen die Companion-Apps wieder ab.' + $nl)
    [void]$sb.Append('-- =====================================================================' + $nl + $nl)
    [void]$sb.Append('begin;' + $nl + $nl)
    [void]$sb.Append($script:NexDumpSchema.Replace("`r`n", "`n").TrimEnd() + $nl + $nl)
    foreach ($r in $Rows) {
        $json = ConvertTo-NexJson $r['data']
        $tag = '$nexloot$'; $n = 0
        while ($json.Contains($tag)) { $n++; $tag = '$nexloot' + $n + '$' }
        [void]$sb.Append('insert into public.nexloot_state (guild, rev, data, updated_at, updated_by)' + $nl)
        [void]$sb.Append('values (' + (ConvertTo-NexSqlText $r['guild']) + ', ' + (Get-NexLong $r['rev']) + ', ' + $tag + $json + $tag + '::jsonb, ')
        $ua = ConvertTo-NexSqlText $r['updated_at']; if ($ua -eq 'null') { $ua = 'now()' } else { $ua += '::timestamptz' }
        [void]$sb.Append($ua + ', ' + (ConvertTo-NexSqlText $r['updated_by']) + ')' + $nl)
        [void]$sb.Append('on conflict (guild) do update set rev = excluded.rev, data = excluded.data, updated_at = excluded.updated_at, updated_by = excluded.updated_by;' + $nl + $nl)
    }
    [void]$sb.Append('commit;' + $nl)
    return $sb.ToString()
}

# Mail mit Anhang schicken. $Mail: @{ to; from; user; pass; host; port; ssl }
function Send-NexMail($Mail, [string] $Subject, [string] $Body, [string] $AttachName, [string] $AttachText) {
    $msg = New-Object System.Net.Mail.MailMessage
    $cl = $null
    try {
        $msg.From = New-Object System.Net.Mail.MailAddress(([string]$Mail.from), 'NexLoot Companion')
        foreach ($to in ([string]$Mail.to -split '[,; ]+')) { if ($to) { $msg.To.Add($to) } }
        $msg.Subject = $Subject
        $msg.SubjectEncoding = [System.Text.Encoding]::UTF8
        $msg.Body = $Body
        $msg.BodyEncoding = [System.Text.Encoding]::UTF8
        if ($AttachName) {
            $bytes = $script:NexUtf8.GetBytes($AttachText)
            $ms = New-Object System.IO.MemoryStream(, $bytes)
            $att = New-Object System.Net.Mail.Attachment($ms, $AttachName, 'text/plain')
            $att.ContentType.CharSet = 'utf-8'
            $msg.Attachments.Add($att)
        }
        $cl = New-Object System.Net.Mail.SmtpClient(([string]$Mail.host), ([int]$Mail.port))
        $cl.EnableSsl = [bool]$Mail.ssl
        $cl.DeliveryMethod = [System.Net.Mail.SmtpDeliveryMethod]::Network
        $cl.UseDefaultCredentials = $false
        if ($Mail.user) { $cl.Credentials = New-Object System.Net.NetworkCredential(([string]$Mail.user), ([string]$Mail.pass)) }
        $cl.Timeout = 30000
        $cl.Send($msg)
    } finally {
        $msg.Dispose()
        if ($null -ne $cl) { $cl.Dispose() }
    }
}

# Fehlertext fuer Menschen (ohne Passwort)
function Get-NexMailError($err, $Mail) {
    $parts = New-Object System.Collections.ArrayList
    $e = $err.Exception
    while ($null -ne $e) { if ($e.Message -and -not $parts.Contains($e.Message)) { [void]$parts.Add($e.Message) }; $e = $e.InnerException }
    $m = ($parts -join ' – ')
    if ($Mail -and $Mail.pass) { $m = $m.Replace([string]$Mail.pass, '***') }
    if ($m -match '5\.7\.[0-9]|535|Authentication|authenticated|not accepted|Anmeldung') {
        return 'Anmeldung beim Mailserver abgelehnt – bitte Absender und App-Passwort prüfen (bei Gmail geht nur ein App-Passwort, nicht das normale Passwort).'
    }
    if ($m -match 'remote name|Remotename|Remoteserver|No such host|resolve|actively refused|verweigert|timed out|Zeitüberschreitung|Unable to connect|Failure sending|Fehler beim Senden') {
        return 'Mailserver nicht erreichbar (' + $m + ')'
    }
    return $m
}

# Welcher Abend ist dran? Vor der eingestellten Uhrzeit: der gestrige, danach: der heutige
function Get-NexBackupSlot([DateTime] $Now, [int] $Hour) {
    $d = $Now.Date
    if ($Now.Hour -lt $Hour) { $d = $d.AddDays(-1) }
    return $d.ToString('yyyy-MM-dd', $script:NexInv)
}

# Einmal pro Abend (bzw. nachgeholt, wenn der PC am Abend aus war). -Force: jetzt sofort (Test im Dialog / Menue)
function Invoke-NexBackup($ctx, $Mail, [DateTime] $Now = [DateTime]::MinValue, [switch] $Force) {
    $out = @{ Sent = $false; Message = ''; Error = '' }
    if ($null -eq $Mail -or -not $Mail.to -or -not $Mail.host -or -not $Mail.from) { return $out }
    if (-not $Force -and -not $Mail.on) { return $out }
    if ($Now -eq [DateTime]::MinValue) { $Now = [DateTime]::Now }
    $state = $ctx.state
    $unix = [long][math]::Floor(($Now.ToUniversalTime() - [DateTime]'1970-01-01').TotalSeconds)
    $slot = Get-NexBackupSlot $Now ([int]$Mail.hour)
    if (-not $Force) {
        if ([string]::CompareOrdinal([string]$state['backupSlot'], $slot) -ge 0) { return $out }
        $fail = Get-NexLong $state['backupFailAt']
        if ($fail -gt 0 -and $unix - $fail -lt 1800 -and $unix -ge $fail) { return $out } # nach einem Fehler 30 Minuten warten
    }
    try {
        $rows = Get-NexStateRows $ctx.cfg
        if ($rows.Count -eq 0) { throw 'In der Datenbank ist noch kein Stand – nichts zu sichern.' }
        $ver = ''; if ($script:AppVersion) { $ver = [string]$script:AppVersion }
        $sql = New-NexSqlDump $rows $Now ([string]$ctx.cfg.name) $ver
        $main = $rows[0]
        foreach ($r in $rows) { if ([string]$r['guild'] -eq [string]$ctx.cfg.guild) { $main = $r } }
        $file = 'NexLoot-Sicherung-' + $Now.ToString('yyyy-MM-dd', $script:NexInv) + '.sql'
        $kb = [math]::Ceiling($script:NexUtf8.GetByteCount($sql) / 1024)
        $subject = 'NexLoot Sicherung ' + $Now.ToString('dd.MM.yyyy', $script:NexInv) + ' – Gilde ' + [string]$main['guild'] + ', Stand ' + (Get-NexLong $main['rev'])
        $body = "Hallo,`r`n`r`nim Anhang die tägliche Sicherung der NexLoot-Datenbank (" + $file + ', ' + $kb + " KB).`r`n" +
            'Gilde ' + [string]$main['guild'] + ', Stand ' + (Get-NexLong $main['rev']) + ', zuletzt geändert von ' + [string]$main['updated_by'] + ".`r`n`r`n" +
            "Zurückspielen: in Supabase im SQL Editor den Inhalt der Datei einfügen und ausführen (Run).`r`n" +
            "Die Datei legt zuerst die Tabelle an (falls sie fehlt) und schreibt dann den Stand hinein.`r`n`r`n" +
            '– NexLoot Companion ' + $ver + ' (' + [string]$ctx.cfg.name + ')'
        Send-NexMail $Mail $subject $body $file $sql
        if ([string]::CompareOrdinal([string]$state['backupSlot'], $slot) -lt 0) { $state['backupSlot'] = $slot }
        $state['backupAt'] = $unix
        if ($state.Contains('backupFailAt')) { $state.Remove('backupFailAt') }
        $out.Sent = $true
        $out.Message = 'Sicherung per Mail an ' + [string]$Mail.to + ' geschickt (Stand ' + (Get-NexLong $main['rev']) + ', ' + $kb + ' KB).'
    } catch {
        $state['backupFailAt'] = $unix
        $out.Error = 'Sicherung per Mail: ' + (Get-NexMailError $_ $Mail)
    }
    return $out
}
