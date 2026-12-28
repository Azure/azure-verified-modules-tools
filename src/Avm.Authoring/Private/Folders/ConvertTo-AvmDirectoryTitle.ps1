function ConvertTo-AvmDirectoryTitle {
    param([Parameter(Mandatory)] [string] $Name)

    $textInfo = [System.Globalization.CultureInfo]::InvariantCulture.TextInfo
    return ($Name -split '[-_ ]+' | ForEach-Object {
            $textInfo.ToTitleCase($_.ToLowerInvariant())
        }) -join ' '
}
