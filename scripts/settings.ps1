# Reads settings from ndx/.env, the file Docker Compose reads for the NDX stack.
# Dot-sourced by init.ps1 and members/run-member-services.ps1, so a value changed
# in ndx/.env reaches the containers and these scripts alike. PowerShell
# counterpart of scripts/settings.sh.
#
# Usage: . scripts/settings.ps1; $value = Get-Setting NAME default
#
# Get-Setting returns NAME from the environment if it is set there, otherwise
# from ndx/.env, otherwise the given default. As in Docker Compose, a value in
# single or double quotes keeps everything between its quotes (double quotes
# also decode the backslash escapes Compose supports, such as \" \\ and \n), and
# an unquoted value ends at " #" (an inline comment).

$NdxEnvFile = Join-Path (Split-Path -Parent $PSScriptRoot) 'ndx/.env'

function Get-Setting {
    param(
        [Parameter(Mandatory)][string]$Name,
        [string]$Default = ''
    )

    $value = ''
    $fromEnvironment = [Environment]::GetEnvironmentVariable($Name)

    if ($null -ne $fromEnvironment) {
        $value = $fromEnvironment
    }
    elseif (Test-Path -LiteralPath $NdxEnvFile -PathType Leaf) {
        # The last assignment of NAME wins, as in Compose. Whitespace may surround
        # the = (`NAME = value` is valid), but the name must match exactly (case
        # included), so NAME does not pick up NAME_OTHER. Whitespace after the =
        # stays in the captured text, so it can still separate an inline comment
        # from an empty value (`NAME= # comment`).
        $assignment = '^\s*' + [regex]::Escape($Name) + '\s*=(.*)$'
        $line = [IO.File]::ReadAllText($NdxEnvFile).Replace("`r", '').Split("`n") |
            Where-Object { $_ -cmatch $assignment } |
            Select-Object -Last 1

        if ($null -ne $line) {
            $value = [regex]::Match($line, $assignment, 'None').Groups[1].Value
            if ($value -match "^\s*'([^']*)'") {
                $value = $Matches[1]
            }
            elseif ($value -match '^\s*"((?:[^"\\]|\\.)*)"') {
                # Inside double quotes Compose decodes only these escapes: \a \b
                # \f \n \r \t \v \$ \" \\ and octal \0NNN. Any other backslash
                # sequence keeps its backslash (\q stays \q). Single quotes decode
                # nothing.
                $value = [regex]::Replace($Matches[1], '\\(?:0([0-7]{3})|[abfnrtv$"\\])', {
                    param($m)
                    if ($m.Groups[1].Success) {
                        $code = [Convert]::ToInt32($m.Groups[1].Value, 8)
                        # Compose leaves an out-of-range value as \NNN (its prefix
                        # rewritten), not as the original \0NNN.
                        if ($code -gt 255) { return '\' + $m.Groups[1].Value }
                        return [string][char]$code
                    }
                    switch ($m.Value[1]) {
                        'a' { [string][char]7 }
                        'b' { [string][char]8 }
                        'f' { [string][char]12 }
                        'n' { "`n" }
                        'r' { "`r" }
                        't' { "`t" }
                        'v' { [string][char]11 }
                        default { [string]$m.Value[1] }
                    }
                })
            }
            else {
                $value = $value -replace '\s+#.*$', ''
                $value = $value.Trim()
            }
        }
    }

    if ([string]::IsNullOrEmpty($value)) { return $Default }
    return $value
}
