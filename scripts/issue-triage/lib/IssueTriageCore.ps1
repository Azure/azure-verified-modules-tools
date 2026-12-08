#Requires -Version 7.4

function Get-AvmIssueTriageConfiguration {
    <#
    .SYNOPSIS
        Load the schema-validated issue triage evidence configuration.
    .OUTPUTS
        Hashtable with the configuration plus StopWordSet and UbiquitousFileTokenSet lookups.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $configPath = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'issue-triage-evidence.json'
    $schemaPath = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'issue-triage-evidence.schema.json'
    $json = [IO.File]::ReadAllText($configPath)
    if (-not (Test-Json -Json $json -SchemaFile $schemaPath -ErrorAction SilentlyContinue)) {
        throw [IO.InvalidDataException]::new("The issue triage evidence configuration is invalid: $configPath")
    }
    $configuration = ConvertFrom-Json -InputObject $json -AsHashtable
    $configuration['StopWordSet'] = [Collections.Generic.HashSet[string]]::new(
        [string[]]$configuration['stopWords'], [StringComparer]::Ordinal)
    $configuration['UbiquitousFileTokenSet'] = [Collections.Generic.HashSet[string]]::new(
        [string[]]$configuration['ubiquitousFileTokens'], [StringComparer]::Ordinal)
    return $configuration
}

function ConvertFrom-AvmIssueTriageJson {
    <#
    .SYNOPSIS
        Parse JSON into ordinal ordered dictionaries and lists without converting date strings.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Json)

    $options = [Text.Json.JsonDocumentOptions]::new()
    $options.MaxDepth = 256
    $document = [Text.Json.JsonDocument]::Parse($Json, $options)
    try {
        $objectKind = [Text.Json.JsonValueKind]::Object
        $arrayKind = [Text.Json.JsonValueKind]::Array
        $newContainer = {
            param([Text.Json.JsonElement] $Element)
            if ($Element.ValueKind -eq $objectKind) { return , [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal) }
            return , [Collections.Generic.List[object]]::new()
        }
        $root = $document.RootElement
        if ($root.ValueKind -ne $objectKind -and $root.ValueKind -ne $arrayKind) { return ConvertFrom-AvmIssueTriageJsonScalar -Element $root }
        $result = & $newContainer $root
        $pending = [Collections.Generic.Stack[object]]::new()
        $pending.Push([Tuple]::Create([object]$root, [object]$result))
        while ($pending.Count -gt 0) {
            $entry = $pending.Pop()
            $element = [Text.Json.JsonElement]$entry.Item1
            $container = $entry.Item2
            if ($element.ValueKind -eq $objectKind) {
                foreach ($property in $element.EnumerateObject()) {
                    $value = $property.Value
                    $kind = $value.ValueKind
                    if ($kind -eq $objectKind -or $kind -eq $arrayKind) {
                        $child = & $newContainer $value
                        $container[$property.Name] = $child
                        $pending.Push([Tuple]::Create([object]$value, [object]$child))
                    }
                    elseif ($kind -eq [Text.Json.JsonValueKind]::String) { $container[$property.Name] = $value.GetString() }
                    else { $container[$property.Name] = ConvertFrom-AvmIssueTriageJsonScalar -Element $value }
                }
            }
            else {
                foreach ($value in $element.EnumerateArray()) {
                    $kind = $value.ValueKind
                    if ($kind -eq $objectKind -or $kind -eq $arrayKind) {
                        $child = & $newContainer $value
                        $container.Add($child)
                        $pending.Push([Tuple]::Create([object]$value, [object]$child))
                    }
                    elseif ($kind -eq [Text.Json.JsonValueKind]::String) { $container.Add($value.GetString()) }
                    else { $container.Add((ConvertFrom-AvmIssueTriageJsonScalar -Element $value)) }
                }
            }
        }
        return , $result
    }
    finally {
        $document.Dispose()
    }
}

function ConvertFrom-AvmIssueTriageJsonScalar {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [Text.Json.JsonElement] $Element)

    switch ($Element.ValueKind) {
        ([Text.Json.JsonValueKind]::String) { return $Element.GetString() }
        ([Text.Json.JsonValueKind]::Number) {
            $integer = [long]0
            if ($Element.TryGetInt64([ref]$integer)) { return $integer }
            return $Element.GetDouble()
        }
        ([Text.Json.JsonValueKind]::True) { return $true }
        ([Text.Json.JsonValueKind]::False) { return $false }
    }
    return $null
}
function ConvertTo-AvmIssueTriageJson {
    <#
    .SYNOPSIS
        Serialize a value with jq's output format: two-space indentation, or compact output.
    .DESCRIPTION
        Escapes strings the way jq does and preserves dictionary insertion order unless
        SortKeys is set, which orders keys ordinally like the gojq encoder used by gh --jq.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()] [object] $InputObject,
        [switch] $Compress,
        [switch] $SortKeys
    )

    $builder = [Text.StringBuilder]::new()
    Add-AvmIssueTriageJsonValue -Builder $builder -Value $InputObject -Indent '' -Compress:$Compress -SortKeys:$SortKeys
    return $builder.ToString()
}

function Add-AvmIssueTriageJsonValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [Text.StringBuilder] $Builder,
        [AllowNull()] [object] $Value,
        [AllowEmptyString()] [string] $Indent,
        [switch] $Compress,
        [switch] $SortKeys
    )

    if ($null -eq $Value) { [void]$Builder.Append('null'); return }
    if ($Value -is [bool]) { [void]$Builder.Append($(if ($Value) { 'true' } else { 'false' })); return }
    if ($Value -is [string] -or $Value -is [char]) { [void]$Builder.Append((ConvertTo-AvmIssueTriageJsonString -Text ([string]$Value))); return }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte] -or
        $Value -is [uint32] -or $Value -is [uint64] -or $Value -is [decimal]) {
        [void]$Builder.Append(([decimal]$Value).ToString([Globalization.CultureInfo]::InvariantCulture))
        return
    }
    if ($Value -is [double] -or $Value -is [single]) {
        $number = [double]$Value
        if ([double]::IsNaN($number) -or [double]::IsInfinity($number)) {
            throw [IO.InvalidDataException]::new('JSON output cannot contain NaN or infinity.')
        }
        $text = if ([math]::Floor($number) -eq $number -and [math]::Abs($number) -lt 1e17) {
            ([long]$number).ToString([Globalization.CultureInfo]::InvariantCulture)
        }
        else { $number.ToString('R', [Globalization.CultureInfo]::InvariantCulture) }
        [void]$Builder.Append($text)
        return
    }
    $childIndent = "$Indent  "
    if ($Value -is [Collections.IDictionary]) {
        $keys = [string[]]@($Value.Keys)
        if ($SortKeys) { [Array]::Sort($keys, [StringComparer]::Ordinal) }
        if ($keys.Count -eq 0) { [void]$Builder.Append('{}'); return }
        [void]$Builder.Append('{')
        for ($index = 0; $index -lt $keys.Count; $index++) {
            if ($index -gt 0) { [void]$Builder.Append(',') }
            if (-not $Compress) { [void]$Builder.Append("`n").Append($childIndent) }
            [void]$Builder.Append((ConvertTo-AvmIssueTriageJsonString -Text $keys[$index]))
            [void]$Builder.Append($(if ($Compress) { ':' } else { ': ' }))
            Add-AvmIssueTriageJsonValue -Builder $Builder -Value $Value[$keys[$index]] -Indent $childIndent -Compress:$Compress -SortKeys:$SortKeys
        }
        if (-not $Compress) { [void]$Builder.Append("`n").Append($Indent) }
        [void]$Builder.Append('}')
        return
    }
    if ($Value -is [Collections.IEnumerable]) {
        $items = @($Value)
        if ($items.Count -eq 0) { [void]$Builder.Append('[]'); return }
        [void]$Builder.Append('[')
        for ($index = 0; $index -lt $items.Count; $index++) {
            if ($index -gt 0) { [void]$Builder.Append(',') }
            if (-not $Compress) { [void]$Builder.Append("`n").Append($childIndent) }
            Add-AvmIssueTriageJsonValue -Builder $Builder -Value $items[$index] -Indent $childIndent -Compress:$Compress -SortKeys:$SortKeys
        }
        if (-not $Compress) { [void]$Builder.Append("`n").Append($Indent) }
        [void]$Builder.Append(']')
        return
    }
    throw [IO.InvalidDataException]::new("Cannot serialize a value of type $($Value.GetType().FullName) as JSON.")
}

function ConvertTo-AvmIssueTriageJsonString {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Text)

    $escaped = [regex]::Replace($Text, '[\x00-\x1f"\\\x7f]', {
            param($match)
            switch ([int][char]$match.Value) {
                0x22 { return '\"' }
                0x5c { return '\\' }
                0x08 { return '\b' }
                0x0c { return '\f' }
                0x0a { return '\n' }
                0x0d { return '\r' }
                0x09 { return '\t' }
                default { return '\u{0:x4}' -f $_ }
            }
        })
    return '"' + $escaped + '"'
}

function Write-AvmIssueTriageTextFile {
    <#
    .SYNOPSIS
        Write text as UTF-8 without a byte order mark.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Content
    )

    if ($PSCmdlet.ShouldProcess($Path, 'Write issue triage evidence')) {
        [IO.File]::WriteAllText($Path, $Content, [Text.UTF8Encoding]::new($false))
    }
}

function Write-AvmIssueTriageJsonFile {
    <#
    .SYNOPSIS
        Write one JSON value followed by a newline, matching `jq ... > file`.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [AllowNull()] [object] $InputObject,
        [switch] $Compress,
        [switch] $SortKeys
    )

    $json = ConvertTo-AvmIssueTriageJson -InputObject $InputObject -Compress:$Compress -SortKeys:$SortKeys
    if ($PSCmdlet.ShouldProcess($Path, 'Write issue triage evidence')) {
        Write-AvmIssueTriageTextFile -Path $Path -Content "$json`n" -Confirm:$false
    }
}

function Read-AvmIssueTriageJsonFile {
    <#
    .SYNOPSIS
        Read a JSON evidence file, returning $null when it is missing, empty, or invalid.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path)

    if (-not [IO.File]::Exists($Path)) { return $null }
    $text = [IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try {
        return , (ConvertFrom-AvmIssueTriageJson -Json $text)
    }
    catch {
        Write-Verbose "Ignoring unreadable JSON evidence file ${Path}: $($_.Exception.Message)"
        return $null
    }
}

function Get-AvmIssueTriageJsonProperty {
    <#
    .SYNOPSIS
        Navigate a parsed JSON value with jq null propagation (`.a.b.c`).
    .DESCRIPTION
        Missing keys and null parents yield $null. Indexing a non-object value throws,
        as jq does.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()] [object] $InputObject,
        [Parameter(Mandatory)] [string[]] $Path
    )

    $value = $InputObject
    foreach ($name in $Path) {
        if ($null -eq $value) { return $null }
        if ($value -isnot [Collections.IDictionary]) {
            throw [IO.InvalidDataException]::new("Cannot index $($value.GetType().Name) with '$name'.")
        }
        if ($value.Contains($name)) { $value = $value[$name] } else { $value = $null }
    }
    return , $value
}

function Get-AvmIssueTriageJsonArrayItem {
    <#
    .SYNOPSIS
        Enumerate a JSON array like jq `.[]?`: null and non-arrays yield nothing.
    #>
    [CmdletBinding()]
    param([AllowNull()] [object] $InputObject)

    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [Collections.IDictionary]) { return }
    if ($InputObject -is [Collections.IEnumerable]) {
        foreach ($item in $InputObject) { , $item }
    }
}

function Test-AvmIssueTriageJsonTruthy {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Value)

    return -not ($null -eq $Value -or ($Value -is [bool] -and -not $Value))
}

function Get-AvmIssueTriageJsonFallback {
    <#
    .SYNOPSIS
        Apply jq's `//` operator: return Fallback when Value is null or false.
    #>
    [CmdletBinding()]
    param([AllowNull()] [object] $Value, [AllowNull()] [object] $Fallback)

    if (Test-AvmIssueTriageJsonTruthy -Value $Value) { return , $Value }
    return , $Fallback
}

function ConvertTo-AvmIssueTriageIssueNumber {
    <#
    .SYNOPSIS
        Apply jq's `tonumber? // .` to an issue number string.
    #>
    [CmdletBinding()]
    param([AllowNull()] [string] $Value)

    $number = [long]0
    if ($null -ne $Value -and $Value -cmatch '^-?[0-9]+$' -and [long]::TryParse($Value, [ref]$number)) { return $number }
    $real = [double]0
    if ($null -ne $Value -and $Value -cmatch '^-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?$' -and
        [double]::TryParse($Value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$real)) {
        return $real
    }
    return [string]$Value
}

function ConvertTo-AvmIssueTriageAsciiCase {
    <#
    .SYNOPSIS
        Apply jq's ascii_downcase or ascii_upcase, leaving non-ASCII characters unchanged.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [switch] $Upper
    )

    $pattern = if ($Upper) { '[a-z]+' } else { '[A-Z]+' }
    if ($Upper) {
        return [regex]::Replace($Text, $pattern, { param($match) $match.Value.ToUpperInvariant() })
    }
    return [regex]::Replace($Text, $pattern, { param($match) $match.Value.ToLowerInvariant() })
}

function Measure-AvmIssueTriageCodePoint {
    <#
    .SYNOPSIS
        Count Unicode code points, matching jq string length.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Text)

    $count = 0
    for ($index = 0; $index -lt $Text.Length; $index++) {
        if ([char]::IsHighSurrogate($Text[$index]) -and $index + 1 -lt $Text.Length -and [char]::IsLowSurrogate($Text[$index + 1])) {
            $index++
        }
        $count++
    }
    return $count
}

function Select-AvmIssueTriageCodePointPrefix {
    <#
    .SYNOPSIS
        Return the first Count code points, matching jq `.[0:Count]` on strings.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [int] $Count
    )

    if ($Text.Length -le $Count) { return $Text }
    $index = 0
    $taken = 0
    while ($index -lt $Text.Length -and $taken -lt $Count) {
        if ([char]::IsHighSurrogate($Text[$index]) -and $index + 1 -lt $Text.Length -and [char]::IsLowSurrogate($Text[$index + 1])) {
            $index += 2
        }
        else { $index++ }
        $taken++
    }
    return $Text.Substring(0, $index)
}

function Get-AvmIssueTriageSortedUniqueString {
    <#
    .SYNOPSIS
        Sort strings ordinally and remove duplicates, matching jq `unique` on strings.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()] [object] $InputObject)

    $set = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($item in @(Get-AvmIssueTriageJsonArrayItem -InputObject $InputObject)) {
        if ($null -ne $item) { [void]$set.Add([string]$item) }
    }
    return , [string[]]@($set)
}

function Get-AvmIssueTriageSortedUniqueNumber {
    <#
    .SYNOPSIS
        Sort numbers ascending and remove duplicates, matching jq `unique` on numbers.
    #>
    [CmdletBinding()]
    [OutputType([long[]])]
    param([AllowNull()] [object] $InputObject)

    $set = [Collections.Generic.SortedSet[long]]::new()
    foreach ($item in @(Get-AvmIssueTriageJsonArrayItem -InputObject $InputObject)) {
        if ($null -ne $item) { [void]$set.Add([long]$item) }
    }
    return , [long[]]@($set)
}

function Get-AvmIssueTriageLexicalToken {
    <#
    .SYNOPSIS
        Tokenize text exactly like the triage workflow's jq `tokens` definition.
    .DESCRIPTION
        Lowercases ASCII, splits on anything outside [a-z0-9_], also emits snake_case
        parts, keeps tokens of at least four characters, strips a simple plural s,
        drops stop words, and returns the ordinal sorted unique set.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [Collections.Generic.HashSet[string]] $StopWordSet
    )

    $set = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    $normalized = [regex]::Replace((ConvertTo-AvmIssueTriageAsciiCase -Text $Text), '[^a-z0-9_]+', ' ')
    foreach ($raw in $normalized.Split(' ')) {
        $parts = [Collections.Generic.List[string]]::new()
        $parts.Add($raw)
        if ($raw.Contains('_')) { $parts.AddRange([string[]]$raw.Split('_')) }
        foreach ($part in $parts) {
            if ($part.Length -lt 4) { continue }
            $token = $part
            if ($token.Length -gt 4 -and $token -cmatch '^[a-z][a-z0-9_]*s$' -and -not $token.EndsWith('ss', [StringComparison]::Ordinal)) {
                $token = $token.Substring(0, $token.Length - 1)
            }
            if (-not $StopWordSet.Contains($token)) { [void]$set.Add($token) }
        }
    }
    return , [string[]]@($set)
}

function Get-AvmIssueTriageTokenOverlap {
    <#
    .SYNOPSIS
        Return the ordinal sorted tokens present in both lists.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowEmptyCollection()] [string[]] $Left = @(),
        [AllowEmptyCollection()] [string[]] $Right = @()
    )

    $rightSet = [Collections.Generic.HashSet[string]]::new([string[]]@($Right), [StringComparer]::Ordinal)
    return , (Get-AvmIssueTriageSortedUniqueString -InputObject @($Left | Where-Object { $rightSet.Contains($_) }))
}

function Get-AvmIssueTriageTokenDifference {
    <#
    .SYNOPSIS
        Apply jq array subtraction to token lists, preserving order.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowEmptyCollection()] [string[]] $Left = @(),
        [AllowEmptyCollection()] [string[]] $Right = @()
    )

    $rightSet = [Collections.Generic.HashSet[string]]::new([string[]]@($Right), [StringComparer]::Ordinal)
    return , [string[]]@($Left | Where-Object { -not $rightSet.Contains($_) })
}

function Get-AvmIssueTriageBodyProse {
    <#
    .SYNOPSIS
        Drop issue-form headings, empty-answer markers, and fixed boilerplate lines.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $Boilerplate
    )

    $kept = foreach ($line in $Text.Replace("`r", '').Split("`n")) {
        if ($line.StartsWith('### ', [StringComparison]::Ordinal) -or $line -ceq '_No response_') { continue }
        $isBoilerplate = $false
        foreach ($phrase in $Boilerplate) {
            if ($line.Contains($phrase, [StringComparison]::Ordinal)) { $isBoilerplate = $true; break }
        }
        if (-not $isBoilerplate) { $line }
    }
    return (@($kept) -join "`n")
}

function Split-AvmIssueTriageString {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [string] $Separator
    )

    return , $Text.Split([string[]]@($Separator), [StringSplitOptions]::None)
}

function Get-AvmIssueTriageErrorLine {
    <#
    .SYNOPSIS
        Format recorded errors like `split("\n") | map(select(length > 0) | .[0:240]) | .[0:20]`.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowEmptyCollection()] [Collections.Generic.List[string]] $ErrorLog)

    $lines = foreach ($entry in $ErrorLog) {
        foreach ($line in $entry.Split("`n")) {
            if ($line.Length -gt 0) { Select-AvmIssueTriageCodePointPrefix -Text $line -Count 240 }
        }
    }
    return , [string[]]@(@($lines) | Select-Object -First 20)
}

function Add-AvmIssueTriageError {
    <#
    .SYNOPSIS
        Record a failure in an evidence error log, preceded by any captured command error text.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[string]] $ErrorLog,
        [Parameter(Mandatory)] [string] $Message,
        [AllowNull()] [Management.Automation.ErrorRecord] $ErrorRecord
    )

    if ($null -ne $ErrorRecord -and -not [string]::IsNullOrWhiteSpace($ErrorRecord.Exception.Message)) {
        $ErrorLog.Add($ErrorRecord.Exception.Message.Trim())
    }
    $ErrorLog.Add($Message)
}

function Invoke-AvmIssueTriageGitHubCli {
    <#
    .SYNOPSIS
        Run a read-only gh command and parse its JSON standard output.
    .DESCRIPTION
        Invokes gh through Invoke-AvmProcess with an argument array and the shared
        network retry policy. The caller's GH_HOST is kept, so gh-aw's local API
        proxy still applies. A non-zero exit throws AvmGitHubException with gh's
        error text so callers can record it without failing the job.
    .PARAMETER ArgumentList
        Arguments passed verbatim to gh.
    .PARAMETER TimeoutSec
        Optional per-invocation timeout; 0 disables it.
    .PARAMETER Raw
        Return standard output as text instead of parsing it as JSON.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]] $ArgumentList,
        [ValidateRange(0, 3600)] [int] $TimeoutSec = 0,
        [switch] $Raw
    )

    $gh = Get-AvmApplicationPath -Name gh
    $result = Invoke-AvmProcess -FilePath $gh -ArgumentList $ArgumentList -IgnoreExitCode -RetryNetworkFailure `
        -TimeoutSec $TimeoutSec -Label "gh $($ArgumentList[0]) $($ArgumentList[1])" `
        -EnvVars @{ GH_PROMPT_DISABLED = '1'; GH_DEBUG = $null; NO_COLOR = '1'; GH_PAGER = $null }
    if ($result.ExitCode -ne 0) {
        $detail = ([string]$result.StdErr).Trim()
        if (-not $detail) { $detail = "gh exited with code $($result.ExitCode)" }
        $statusCode = 0
        $statusMatch = [regex]::Match($detail, '\(HTTP (?<code>\d{3})\)')
        if ($statusMatch.Success) { $statusCode = [int]$statusMatch.Groups['code'].Value }
        throw [AvmGitHubException]::new($detail, $statusCode)
    }
    if ($Raw) { return [string]$result.StdOut }
    return , (ConvertFrom-AvmIssueTriageJson -Json ([string]$result.StdOut))
}

function Get-AvmIssueTriagePaginatedItem {
    <#
    .SYNOPSIS
        Flatten `gh api --paginate --slurp` output for array endpoints.
    #>
    [CmdletBinding()]
    param([AllowNull()] [object] $Pages)

    foreach ($page in @(Get-AvmIssueTriageJsonArrayItem -InputObject $Pages)) {
        if ($page -is [Collections.IDictionary] -or $page -is [string] -or $null -eq $page) {
            throw [IO.InvalidDataException]::new('Expected every page of a paginated collection to be an array.')
        }
        foreach ($item in $page) { , $item }
    }
}

function Get-AvmIssueTriageFileSystemEntry {
    <#
    .SYNOPSIS
        Enumerate entries below a directory like `find` without following symbolic links.
    .DESCRIPTION
        Returns objects with the root-relative Path (always '/' separated), Name, and
        whether the entry is a real directory or regular file. Symbolic links are
        returned but never traversed and are neither files nor directories. A missing
        start directory yields nothing.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $RelativePath,
        [switch] $NoRecurse
    )

    $options = [IO.EnumerationOptions]::new()
    $options.RecurseSubdirectories = $false
    $options.AttributesToSkip = [IO.FileAttributes]0
    $options.IgnoreInaccessible = $true
    $options.MatchType = [IO.MatchType]::Simple
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($RelativePath)
    while ($pending.Count -gt 0) {
        $relative = $pending.Pop()
        $directory = [IO.DirectoryInfo]::new((Join-Path $Root $relative))
        if (-not $directory.Exists) { continue }
        $children = [Collections.Generic.List[IO.FileSystemInfo]]::new()
        $children.AddRange($directory.EnumerateFileSystemInfos('*', $options))
        foreach ($child in $children) {
            $isLink = $null -ne $child.LinkTarget
            $isDirectory = -not $isLink -and $child -is [IO.DirectoryInfo]
            [pscustomobject]@{
                Path        = "$relative/$($child.Name)"
                Name        = $child.Name
                IsDirectory = $isDirectory
                IsFile      = -not $isLink -and $child -is [IO.FileInfo]
            }
            if ($isDirectory -and -not $NoRecurse) { $pending.Push("$relative/$($child.Name)") }
        }
    }
}

function Compare-AvmIssueTriageVersionString {
    <#
    .SYNOPSIS
        Compare strings like GNU `sort -V`, breaking ties ordinally.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Left,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Right
    )

    $order = {
        param([int] $Character)
        if ($Character -ge 0x30 -and $Character -le 0x39) { return 0 }
        if (($Character -ge 0x41 -and $Character -le 0x5a) -or ($Character -ge 0x61 -and $Character -le 0x7a)) { return $Character }
        if ($Character -eq 0x7e) { return -1 }
        if ($Character -gt 0) { return $Character + 256 }
        return 0
    }
    $isDigit = { param([string] $Text, [int] $Index) $Index -lt $Text.Length -and [char]::IsAsciiDigit($Text[$Index]) }
    $i = 0
    $j = 0
    while ($i -lt $Left.Length -or $j -lt $Right.Length) {
        while (($i -lt $Left.Length -and -not (& $isDigit $Left $i)) -or ($j -lt $Right.Length -and -not (& $isDigit $Right $j))) {
            $a = if ($i -lt $Left.Length) { & $order ([int]$Left[$i]) } else { 0 }
            $b = if ($j -lt $Right.Length) { & $order ([int]$Right[$j]) } else { 0 }
            if ($a -ne $b) { return [math]::Sign($a - $b) }
            $i++
            $j++
        }
        while ($i -lt $Left.Length -and $Left[$i] -eq [char]'0') { $i++ }
        while ($j -lt $Right.Length -and $Right[$j] -eq [char]'0') { $j++ }
        $firstDifference = 0
        while ((& $isDigit $Left $i) -and (& $isDigit $Right $j)) {
            if ($firstDifference -eq 0) { $firstDifference = [int]$Left[$i] - [int]$Right[$j] }
            $i++
            $j++
        }
        if (& $isDigit $Left $i) { return 1 }
        if (& $isDigit $Right $j) { return -1 }
        if ($firstDifference -ne 0) { return [math]::Sign($firstDifference) }
    }
    return [math]::Sign([string]::CompareOrdinal($Left, $Right))
}

function Get-AvmIssueTriageSortedVersion {
    <#
    .SYNOPSIS
        Sort strings like GNU `sort -V`, optionally removing duplicates like `sort -uV`.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowEmptyCollection()] [string[]] $InputObject = @(),
        [switch] $Unique
    )

    $list = [Collections.Generic.List[string]]::new()
    foreach ($item in $InputObject) {
        if ($Unique -and $list.Contains($item)) { continue }
        $list.Add($item)
    }
    $comparison = [Comparison[string]] { param($a, $b) Compare-AvmIssueTriageVersionString -Left $a -Right $b }
    $list.Sort($comparison)
    return , $list.ToArray()
}

function Get-AvmIssueTriageStableSortedItem {
    <#
    .SYNOPSIS
        Sort items with a comparison while keeping equal items in input order, like jq sort_by.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()] [object[]] $InputObject = @(),
        [Parameter(Mandatory)] [scriptblock] $Comparison
    )

    $indexed = [Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $InputObject.Count; $index++) {
        $indexed.Add([pscustomobject]@{ Index = $index; Item = $InputObject[$index] })
    }
    $indexed.Sort([Comparison[object]] {
            param($left, $right)
            $result = [int](& $Comparison $left.Item $right.Item)
            if ($result -ne 0) { return $result }
            return $left.Index.CompareTo($right.Index)
        })
    return , [object[]]@($indexed | ForEach-Object { $_.Item })
}

function Compare-AvmIssueTriageJsonScalar {
    <#
    .SYNOPSIS
        Order scalars the way jq sorts: null, false, true, numbers, then strings by code point.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([AllowNull()] [object] $Left, [AllowNull()] [object] $Right)

    $rank = {
        param($Value)
        if ($null -eq $Value) { return 0 }
        if ($Value -is [bool]) { if ($Value) { return 2 } else { return 1 } }
        if ($Value -is [string]) { return 4 }
        return 3
    }
    $leftRank = & $rank $Left
    $rightRank = & $rank $Right
    if ($leftRank -ne $rightRank) { return [math]::Sign($leftRank - $rightRank) }
    if ($leftRank -eq 3) { return ([double]$Left).CompareTo([double]$Right) }
    if ($leftRank -eq 4) { return [math]::Sign([string]::CompareOrdinal($Left, $Right)) }
    return 0
}