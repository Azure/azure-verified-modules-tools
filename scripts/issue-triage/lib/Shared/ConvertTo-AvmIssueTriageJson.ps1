#Requires -Version 7.4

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
