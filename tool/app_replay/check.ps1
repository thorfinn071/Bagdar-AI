# Replays the 41 dev walks through the app and compares the live warnings with
# the committed baseline, tool/app_replay/baseline.json. Exit code 1 on any
# regression or change, or when the exported inputs are missing (see README.md).
#
#   powershell -File tool/app_replay/check.ps1
# After an intended change of the warnings, rewrite the baseline and commit it
# with the change:
#   powershell -File tool/app_replay/check.ps1 -UpdateBaseline

param(
  [switch]$UpdateBaseline,
  [switch]$AcceptRegressions
)

$ErrorActionPreference = "Continue"
$RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
Set-Location -LiteralPath $RepoRoot

$inputs = "output/app-replay/inputs"
if (-not (Test-Path -LiteralPath $inputs)) {
  Write-Host "app replay check: FAIL, $inputs is missing. Export it with tool/app_replay/export_inputs.py (tool/app_replay/README.md)." -ForegroundColor Red
  exit 1
}

flutter test --no-pub tool/app_replay/app_replay_test.dart
if ($LASTEXITCODE -ne 0) {
  Write-Host "app replay check: FAIL, the replay did not complete" -ForegroundColor Red
  exit 1
}

$evaluateArgs = @("-B", "tool/app_replay/evaluate.py")
if ($UpdateBaseline) { $evaluateArgs += "--update-baseline" } else { $evaluateArgs += "--check" }
if ($AcceptRegressions) { $evaluateArgs += "--accept-regressions" }
python @evaluateArgs
exit $LASTEXITCODE
