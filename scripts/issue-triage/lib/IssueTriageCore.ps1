#Requires -Version 7.4

function Get-AvmIssueTriageConfiguration {
    <#
    .SYNOPSIS
        Load the schema-validated issue triage evidence configuration.
    .DESCRIPTION
        Reads issue-triage-evidence.json and validates it against issue-triage-evidence.schema.json.
        The pullRequests, duplicates, and release sections tune each evidence lookup.
        The limits section bounds error lines, excerpts, file names, signal tokens, and rendered lists.
        An invalid file throws instead of falling back to defaults.
    .EXAMPLE
        $configuration = Get-AvmIssueTriageConfiguration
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
    .DESCRIPTION
        Uses System.Text.Json so date-like strings stay strings and duplicate keys keep ordinal case.
        Objects become ordinal OrderedDictionary values and arrays become List[object] values.
    .PARAMETER Json
        JSON text to parse.
    .EXAMPLE
        ConvertFrom-AvmIssueTriageJson -Json '{"number":7593,"labels":["bug"]}'
    .OUTPUTS
        OrderedDictionary for an object, List[object] for an array, or a string, long, double, boolean, or $null scalar.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary], [System.Collections.Generic.List[object]], [object[]], [string], [long], [double], [bool])]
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
    <#
    .SYNOPSIS
        Convert a JSON scalar element to a string, long, double, boolean, or $null.
    .DESCRIPTION
        Integral numbers that fit in a long stay integral, matching how jq prints them.
    .PARAMETER Element
        JSON element that holds a string, number, boolean, or null.
    .EXAMPLE
        ConvertFrom-AvmIssueTriageJsonScalar -Element ([Text.Json.JsonDocument]::Parse('42').RootElement)
    .OUTPUTS
        String, long, double, boolean, or $null.
    #>
    [CmdletBinding()]
    [OutputType([string], [long], [double], [bool])]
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
    .PARAMETER InputObject
        Value to serialize: a dictionary, enumerable, string, number, boolean, or $null.
    .PARAMETER Compress
        Write compact JSON without whitespace, like jq -c.
    .PARAMETER SortKeys
        Order dictionary keys ordinally, like jq -S.
    .EXAMPLE
        ConvertTo-AvmIssueTriageJson -InputObject ([ordered]@{ loaded = $true; state = 'open' }) -Compress -SortKeys
    .OUTPUTS
        String with the JSON text, without a trailing newline.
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
    <#
    .SYNOPSIS
        Append one value's jq-formatted JSON to a string builder, recursing into containers.
    .PARAMETER Builder
        String builder that receives the JSON text.
    .PARAMETER Value
        Value to serialize.
    .PARAMETER Indent
        Indentation of the current nesting level.
    .PARAMETER Compress
        Write compact JSON without whitespace.
    .PARAMETER SortKeys
        Order dictionary keys ordinally.
    .EXAMPLE
        Add-AvmIssueTriageJsonValue -Builder ([Text.StringBuilder]::new()) -Value @(1, 2) -Indent '' -Compress
    .OUTPUTS
        None. Appends to Builder.
    #>
    [CmdletBinding()]
    [OutputType([void])]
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
    <#
    .SYNOPSIS
        Quote and escape a string the way jq writes JSON strings.
    .DESCRIPTION
        Escapes control characters and DEL as \u00XX and keeps other characters, including non-ASCII, unescaped.
    .PARAMETER Text
        String to quote.
    .EXAMPLE
        ConvertTo-AvmIssueTriageJsonString -Text "line one`nline two"
    .OUTPUTS
        String with the quoted JSON literal.
    #>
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
    .PARAMETER Path
        File to create or overwrite.
    .PARAMETER Content
        Exact text to write, including any trailing newline.
    .EXAMPLE
        Write-AvmIssueTriageTextFile -Path /tmp/gh-aw/agent/issue-number.txt -Content "7593`n"
    .OUTPUTS
        None. Writes the file at Path.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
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
    .PARAMETER Path
        File to create or overwrite.
    .PARAMETER InputObject
        Value to serialize.
    .PARAMETER Compress
        Write compact JSON, like jq -c.
    .PARAMETER SortKeys
        Order dictionary keys ordinally, like jq -S.
    .EXAMPLE
        Write-AvmIssueTriageJsonFile -Path /tmp/gh-aw/agent/repo-labels.json -InputObject @()
    .OUTPUTS
        None. Writes the file at Path.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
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
    .DESCRIPTION
        Evidence files written by earlier sections may be absent after a failure.
        Callers treat $null as unavailable evidence, never as a negative result.
    .PARAMETER Path
        Evidence file to read.
    .EXAMPLE
        Read-AvmIssueTriageJsonFile -Path /tmp/gh-aw/agent/module-scope.json
    .OUTPUTS
        Parsed JSON value from ConvertFrom-AvmIssueTriageJson, or $null.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary], [System.Collections.Generic.List[object]], [object[]], [string], [long], [double], [bool])]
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
    .PARAMETER InputObject
        Parsed JSON value to navigate.
    .PARAMETER Path
        Property names to follow, outermost first.
    .EXAMPLE
        Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'closed_by', 'login'
    .OUTPUTS
        The value at Path, or $null.
    #>
    [CmdletBinding()]
    [OutputType([object], [object[]])]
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
    .DESCRIPTION
        Each item is written with the unary comma, so nested arrays reach the pipeline intact.
    .PARAMETER InputObject
        Parsed JSON value to enumerate.
    .EXAMPLE
        Get-AvmIssueTriageJsonArrayItem -InputObject $labels
    .OUTPUTS
        Each array item, one at a time.
    #>
    [CmdletBinding()]
    [OutputType([object], [array])]
    param([AllowNull()] [object] $InputObject)

    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [Collections.IDictionary]) { return }
    if ($InputObject -is [Collections.IEnumerable]) {
        foreach ($item in $InputObject) { , $item }
    }
}

function Test-AvmIssueTriageJsonTruthy {
    <#
    .SYNOPSIS
        Test a value with jq truthiness: only null and false are false.
    .PARAMETER Value
        Parsed JSON value to test.
    .EXAMPLE
        Test-AvmIssueTriageJsonTruthy -Value 0
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Value)

    return -not ($null -eq $Value -or ($Value -is [bool] -and -not $Value))
}

function Get-AvmIssueTriageJsonFallback {
    <#
    .SYNOPSIS
        Apply jq's `//` operator: return Fallback when Value is null or false.
    .PARAMETER Value
        Value to return when it is truthy.
    .PARAMETER Fallback
        Value to return when Value is null or false.
    .EXAMPLE
        Get-AvmIssueTriageJsonFallback -Value $issue['title'] -Fallback ''
    .OUTPUTS
        Value or Fallback, unchanged.
    #>
    [CmdletBinding()]
    [OutputType([object], [object[]])]
    param([AllowNull()] [object] $Value, [AllowNull()] [object] $Fallback)

    if (Test-AvmIssueTriageJsonTruthy -Value $Value) { return , $Value }
    return , $Fallback
}

function ConvertTo-AvmIssueTriageIssueNumber {
    <#
    .SYNOPSIS
        Apply jq's `tonumber? // .` to an issue number string.
    .DESCRIPTION
        Failure contracts echo the issue number as jq would, so an invalid value stays a string.
    .PARAMETER Value
        Issue number exactly as the workflow received it.
    .EXAMPLE
        ConvertTo-AvmIssueTriageIssueNumber -Value '7593'
    .OUTPUTS
        Long or double when Value is numeric; otherwise the original string.
    #>
    [CmdletBinding()]
    [OutputType([long], [double], [string])]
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
    .PARAMETER Text
        Text to convert.
    .PARAMETER Upper
        Convert to upper case instead of lower case.
    .EXAMPLE
        ConvertTo-AvmIssueTriageAsciiCase -Text 'open' -Upper
    .OUTPUTS
        String.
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
    .PARAMETER Text
        Text to measure.
    .EXAMPLE
        Measure-AvmIssueTriageCodePoint -Text $entry['body_excerpt']
    .OUTPUTS
        Integer count of code points.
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
    .DESCRIPTION
        Never splits a surrogate pair, so the result stays valid UTF-16.
    .PARAMETER Text
        Text to shorten.
    .PARAMETER Count
        Maximum number of code points to keep.
    .EXAMPLE
        Select-AvmIssueTriageCodePointPrefix -Text $body -Count 280
    .OUTPUTS
        String.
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
    .PARAMETER InputObject
        Array of values; null items are skipped and others are converted to strings.
    .EXAMPLE
        Get-AvmIssueTriageSortedUniqueString -InputObject @('b', 'a', 'b')
    .OUTPUTS
        String array.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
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
    .PARAMETER InputObject
        Array of numbers; null items are skipped.
    .EXAMPLE
        Get-AvmIssueTriageSortedUniqueNumber -InputObject @(62, 50, 62)
    .OUTPUTS
        Long array.
    #>
    [CmdletBinding()]
    [OutputType([long[]], [object[]])]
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
    .PARAMETER Text
        Text to tokenize.
    .PARAMETER StopWordSet
        Tokens to drop, from the configuration's StopWordSet.
    .EXAMPLE
        Get-AvmIssueTriageLexicalToken -Text 'Role assignments fail' -StopWordSet $configuration['StopWordSet']
    .OUTPUTS
        String array of tokens.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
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
    .PARAMETER Left
        First token list.
    .PARAMETER Right
        Second token list.
    .EXAMPLE
        Get-AvmIssueTriageTokenOverlap -Left @('blob', 'storage') -Right @('storage')
    .OUTPUTS
        String array.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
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
    .PARAMETER Left
        Tokens to keep unless they appear in Right.
    .PARAMETER Right
        Tokens to remove.
    .EXAMPLE
        Get-AvmIssueTriageTokenDifference -Left @('account', 'blob') -Right @('account')
    .OUTPUTS
        String array.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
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
    .PARAMETER Text
        Issue body.
    .PARAMETER Boilerplate
        Phrases that mark a line as form boilerplate, from issueFormBoilerplate.
    .EXAMPLE
        Get-AvmIssueTriageBodyProse -Text $issue['body'] -Boilerplate $configuration['issueFormBoilerplate']
    .OUTPUTS
        String with the remaining lines joined by newlines.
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
    <#
    .SYNOPSIS
        Split text on a literal separator, keeping empty parts, like jq split.
    .PARAMETER Text
        Text to split.
    .PARAMETER Separator
        Literal separator string.
    .EXAMPLE
        Split-AvmIssueTriageString -Text $body -Separator '### Description'
    .OUTPUTS
        String array.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [string] $Separator
    )

    return , $Text.Split([string[]]@($Separator), [StringSplitOptions]::None)
}

function Get-AvmIssueTriageErrorLine {
    <#
    .SYNOPSIS
        Format recorded errors like `split("\n") | map(select(length > 0) | .[0:N]) | .[0:M]`.
    .DESCRIPTION
        N is limits.errorLineLength and M is limits.errorLineCount from the configuration.
    .PARAMETER ErrorLog
        Recorded error messages, possibly multi-line.
    .PARAMETER Configuration
        Issue triage configuration from Get-AvmIssueTriageConfiguration.
    .EXAMPLE
        Get-AvmIssueTriageErrorLine -ErrorLog $errors -Configuration $configuration
    .OUTPUTS
        String array of non-empty, length-bounded lines.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param(
        [AllowEmptyCollection()] [Collections.Generic.List[string]] $ErrorLog,
        [Parameter(Mandatory)] [hashtable] $Configuration
    )

    $limits = $Configuration['limits']
    $lineLength = [int]$limits['errorLineLength']
    $lines = foreach ($entry in $ErrorLog) {
        foreach ($line in $entry.Split("`n")) {
            if ($line.Length -gt 0) { Select-AvmIssueTriageCodePointPrefix -Text $line -Count $lineLength }
        }
    }
    return , [string[]]@(@($lines) | Select-Object -First ([int]$limits['errorLineCount']))
}

function Add-AvmIssueTriageError {
    <#
    .SYNOPSIS
        Record a failure in an evidence error log, preceded by any captured command error text.
    .PARAMETER ErrorLog
        Error log of the current evidence section.
    .PARAMETER Message
        Description of the failed step.
    .PARAMETER ErrorRecord
        Optional error whose exception message is recorded before Message.
    .EXAMPLE
        Add-AvmIssueTriageError -ErrorLog $errors -ErrorRecord $_ -Message 'timeline: gh api fetch failed for issue #7593'
    .OUTPUTS
        None. Appends to ErrorLog.
    #>
    [CmdletBinding()]
    [OutputType([void])]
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
        network retry policy. A non-zero exit throws AvmGitHubException with gh's
        error text so callers can record it without failing the job.
        The shared Invoke-AvmGitHubApi helper forces GH_HOST=github.com.
        That would bypass the gh-aw DIFC proxy, which routes pre-agent gh calls.
        It also does not support GraphQL or `--paginate --slurp`.
        This wrapper keeps the caller's GH_HOST so the proxy still applies.
    .PARAMETER ArgumentList
        Arguments passed verbatim to gh.
    .PARAMETER TimeoutSec
        Optional per-invocation timeout; 0 disables it.
    .PARAMETER Raw
        Return standard output as text instead of parsing it as JSON.
    .EXAMPLE
        Invoke-AvmIssueTriageGitHubCli -ArgumentList @('api', 'repos/Azure/bicep-registry-modules/issues/7593')
    .OUTPUTS
        Parsed JSON from ConvertFrom-AvmIssueTriageJson, or a string when Raw is set.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary], [System.Collections.Generic.List[object]], [object[]], [string])]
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
    .DESCRIPTION
        Throws when any page is not an array, so a malformed response is never read as an empty result.
    .PARAMETER PaginatedResponse
        Slurped pages: an array whose items are the arrays returned by each page.
    .EXAMPLE
        Get-AvmIssueTriagePaginatedItem -PaginatedResponse (Invoke-AvmIssueTriageGitHubCli -ArgumentList @('api', '--paginate', '--slurp', 'repos/Azure/bicep-registry-modules/issues/7593/events'))
    .OUTPUTS
        Each item of every page, one at a time.
    #>
    [CmdletBinding()]
    [OutputType([object], [array])]
    param([AllowNull()] [object] $PaginatedResponse)

    foreach ($page in @(Get-AvmIssueTriageJsonArrayItem -InputObject $PaginatedResponse)) {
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
    .PARAMETER Root
        Absolute directory that relative paths are resolved against.
    .PARAMETER RelativePath
        Root-relative directory to enumerate, '/' separated.
    .PARAMETER NoRecurse
        Return only the direct children of RelativePath.
    .EXAMPLE
        Get-AvmIssueTriageFileSystemEntry -Root $env:GITHUB_WORKSPACE -RelativePath 'avm/res/storage/storage-account'
    .OUTPUTS
        PSCustomObject with Path, Name, IsDirectory, and IsFile, one per entry.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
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
        $directory = [IO.DirectoryInfo]::new((Join-Path -Path $Root -ChildPath $relative))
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
    .PARAMETER Left
        First version string.
    .PARAMETER Right
        Second version string.
    .EXAMPLE
        Compare-AvmIssueTriageVersionString -Left '0.9.1' -Right '0.10.0'
    .OUTPUTS
        Integer: -1 when Left sorts first, 0 when equal, 1 when Right sorts first.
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
    .PARAMETER InputObject
        Strings to sort.
    .PARAMETER Unique
        Drop exact duplicates before sorting.
    .EXAMPLE
        Get-AvmIssueTriageSortedVersion -InputObject @('0.10.0', '0.9.1') -Unique
    .OUTPUTS
        String array.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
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
    .PARAMETER InputObject
        Items to sort.
    .PARAMETER Comparison
        Script block that takes two items and returns a negative, zero, or positive integer.
    .EXAMPLE
        Get-AvmIssueTriageStableSortedItem -InputObject $candidates -Comparison { param($a, $b) Compare-AvmIssueTriageJsonScalar $a['number'] $b['number'] }
    .OUTPUTS
        Object array in sorted order.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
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
    .PARAMETER Left
        First scalar.
    .PARAMETER Right
        Second scalar.
    .EXAMPLE
        Compare-AvmIssueTriageJsonScalar -Left 62 -Right 50
    .OUTPUTS
        Integer: negative when Left sorts first, 0 when equal, positive when Right sorts first.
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