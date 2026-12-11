# agy-account-power.ps1 — 주계정(primary) 위임 켜기/끄기 헬퍼.
#   주계정을 끄면 주 워처는 그대로 두고 새 위임만 부계정(sub-auto)으로 보낸다.
#   끄기 플래그: <runtimeDir>\primary-pause.flag (뷰어 account-power 가 쓰고 지운다).
#   Test-AgyAnySubAvailable 은 agy-sub-bridge.ps1 의 함수(Select-AgySubSlotOrder · Get-AgySubSlotsBusyState)에 의존한다.
#   이 파일은 그것을 dot-source 하지 않으므로 부르는 쪽에서 먼저 불러 둔다.
# 테스트: tests\delegate-agy\account-power.tests.ps1

function Get-AgyPrimaryPowerFlagPath([string]$RuntimeDir) {
    return (Join-Path $RuntimeDir 'primary-pause.flag')
}

function Test-AgyPrimaryPowerOff([string]$RuntimeDir) {
    if ([string]::IsNullOrWhiteSpace($RuntimeDir)) { return $false }
    try {
        return [bool](Test-Path -LiteralPath (Get-AgyPrimaryPowerFlagPath $RuntimeDir) -PathType Leaf)
    } catch {
        return $false
    }
}

# 지금 받아 줄 부계정이 하나라도 있는지(바로 쓸 수 있는 슬롯이 있거나, 살아 있는 슬롯이 일하는 중이라 곧 받을 수 있으면 $true).
function Test-AgyAnySubAvailable($SubCfg, [string]$BridgeRoot, $PrimaryQuota, [datetime]$NowUtc = [datetime]::UtcNow) {
    if ($null -eq $SubCfg) { return $false }
    $enabled = $false
    if ($SubCfg -is [System.Collections.IDictionary]) {
        $enabled = [bool]$SubCfg['Enabled']
    } elseif ($SubCfg.PSObject.Properties['Enabled']) {
        $enabled = [bool]$SubCfg.Enabled
    }
    if (-not $enabled) { return $false }

    $order = @(Select-AgySubSlotOrder $SubCfg $BridgeRoot @() "" $null $NowUtc 90 $PrimaryQuota)
    if ($order.Count -gt 0) { return $true }
    $busy = Get-AgySubSlotsBusyState $SubCfg $BridgeRoot $NowUtc 60 $PrimaryQuota
    if ($null -ne $busy -and [bool]$busy.HasBusyHealthySlot) { return $true }
    return $false
}
