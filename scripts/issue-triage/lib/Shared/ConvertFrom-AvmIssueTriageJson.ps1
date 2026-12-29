#Requires -Version 7.4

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
