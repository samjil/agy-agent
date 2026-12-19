# agy-delegation-state.ps1 — 지금 Agy 에 위임할 수 있는지 한 단어로 알려 준다(읽기만 한다).
#   ON       위임할 수 있다(주계정이 켜져 있거나, 꺼져 있어도 쓸 수 있는 부계정이 있다)     종료 코드 0
#   API_ONLY 주계정이 꺼져 있고 부계정도 없지만, Gemini API 로 가는 작은 위임은 제출된다      종료 코드 0
#   OFF      위임이 꺼져 있다. 제출해도 submit-task.ps1 이 거절하므로 직접 처리한다           종료 코드 1
# submit-task.ps1 이 제출할 때 보는 것과 같은 함수로 판단한다. 훅에서 자주 부르므로 한도는 새로 조회하지 않고 저장된 값만 쓴다.
# 사용: powershell -File agy-delegation-state.ps1 [-RuntimeDir <폴더>]   또는 dot-source 뒤 Get-AgyDelegationState <폴더>
# 테스트: tests\delegate-agy\account-power.tests.ps1
param([string]$RuntimeDir = "")

function Get-AgyDelegationState([string]$RuntimeDir) {
    if (-not [string]::IsNullOrWhiteSpace($env:AGY_SUB_SLOT)) { return "ON" }
    $flagPath = Join-Path $RuntimeDir "primary-pause.flag"
    if (-not (Test-Path -LiteralPath $flagPath -PathType Leaf)) { return "ON" }

    # 여기부터는 사용자가 주계정 위임을 끈 상태다. 확인하다 오류가 나면 사용자의 뜻대로 꺼진 것으로 본다.
    try {
        . (Join-Path $PSScriptRoot "agy-models.ps1")
        . (Join-Path $PSScriptRoot "agy-sub-bridge.ps1")
        . (Join-Path $PSScriptRoot "agy-account-power.ps1")
        $subCfg = (Get-AgyModelConfig).SubAccounts
        if ($subCfg) {
            $quota = $null
            $quotaFile = Join-Path $RuntimeDir "agy-quota.json"
            if (Test-Path -LiteralPath $quotaFile -PathType Leaf) { $quota = Read-BridgeJson $quotaFile }
            if (Test-AgyAnySubAvailable $subCfg (Get-AgySubBridgeRoot $subCfg) $quota ([datetime]::UtcNow)) { return "ON" }
        }
    } catch {}
    try {
        . (Join-Path $PSScriptRoot "gemini-agent-runner.ps1")
        $api = Test-GeminiApiAgentRoutingEligible -FirstModel "gemini-helium-low"
        if ($api -and [bool]$api.Eligible) { return "API_ONLY" }
    } catch {}
    return "OFF"
}

if ($MyInvocation.InvocationName -eq '.') { return }
if (-not $RuntimeDir) {
    $RuntimeDir = if ($env:AGY_DELEGATE_RUNTIME) { $env:AGY_DELEGATE_RUNTIME } else { Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) "runtime" }
}
$state = Get-AgyDelegationState $RuntimeDir
Write-Output $state
if ($state -eq "OFF") { exit 1 }
exit 0
