@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        # The scripts print to the console on purpose (they are run interactively or over ssh).
        'PSAvoidUsingWriteHost',
        # Helper functions change state by design; -WhatIf/-Confirm support is not wanted.
        'PSUseShouldProcessForStateChangingFunctions',
        # Function names are an internal API (Ensure-*, plural nouns); renaming would touch
        # every caller for no behavioural gain.
        'PSUseApprovedVerbs',
        'PSUseSingularNouns',
        # Empty catch blocks are deliberate best-effort cleanup and probing (the failure is
        # expected and ignored).
        'PSAvoidUsingEmptyCatchBlock',
        # run-task.ps1 and chrome-cdp.ps1 declare parameters that are read through the
        # script scope or $PSBoundParameters, which the analyzer cannot see.
        'PSReviewUnusedParameter',
        # Scripts are UTF-8 without BOM on purpose (.gitattributes keeps bytes stable; they
        # run under PowerShell 7).
        'PSUseBOMForUnicodeEncodedFile'
    )
}
