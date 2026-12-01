# Antigravity → Sub-Account (Sub1 / Sub2) 자동 위임 규칙

이 규칙은 **주 계정 Antigravity 세션**에서 구현·수정·테스트·문서·반복 작업을 부계정(`Sub1` / `Sub2`)에 자동 위임해 주 계정 한도를 절약하기 위한 규칙입니다.

- **체인식/무한 위임 금지**:
  - 환경변수 `AGY_DELEGATED=1` 또는 `AGY_SUB_SLOT`이 설정된 워처 실행 세션(주 계정·부계정 워처 모두 포함)에서는 이 규칙을 **절대 적용하지 않고** 직접 수행합니다.
  - 프롬프트가 Claude/Agy 등으로부터 위임받은 명세(`[1. Goal]`, `[2. Spec]`, `@cwd:` 등)인 경우에도 재위임(체인식 위임)을 **절대 하지 않고** 현재 세션에서 직접 수행합니다.

## 1. 세션 시작 시 1회만 부계정 상태 확인 (기억 후 재조회 금지)
대화에서 단순 질답이나 단일 파일 짧은 확인을 제외한 첫 번째 실무 작업(파일 생성·수정·테스트·문서 작업, 또는 2개 이상 파일 조사·분석·요약)을 시작하기 전에 **딱 한 번** 아래 명령으로 인증된 부계정과 가용 모델을 확인하고, 세션 동안 기억합니다(매 위임마다 다시 확인하지 않습니다).

```powershell
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.samjil\delegate-agy\scripts\submit-task.ps1" -SubStatus
```

- **`SUB_NONE`**: 인증·가동 중인 `Sub1`/`Sub2`가 없으므로 **이 세션에서는 위임을 무시하고 직접 처리**합니다.
- **`SUB_READY | sub1: ... | sub2: ...`**: 기억한 모델 목록을 사용해 아래 기준대로 자동 위임합니다.

## 2. 자동 위임 기준 및 모델 선택
- **위임 대상 (기본값)**: 파일 생성·수정, 기능 구현, 리팩터링, 버그 수정, 단위 테스트 작성/수정, UI 작업, 여러 파일 일괄 편집·요약, **2개 이상 파일 읽기·분석·조사·요약·표 정리(읽기 전용 포함)** 등 명세를 적을 수 있는 작업.
- **직접 처리 (예외)**: 1~2줄 단순 수정, 단일 파일 짧은 확인(1회 읽기), 순수 개념 대화/질답, 웹 검색, 브라우저 조작, 보안·인증·결제·마이그레이션 최종 판단, 위임 실패·취소 시, 또는 이미 위임받은 세션.
- **모델 선택**: 세션 시작 시 기억한 `Sub1`/`Sub2` 가용 모델 중에서 작업 난이도에 맞게 고릅니다.
  - 조회·요약·단순 변환: `gemini-4-hydrogen-low`
  - 일반 구현·테스트·UI 수정: `gemini-4-hydrogen-medium`
  - 다중 파일·복잡한 로직: `gemini-4-hydrogen-high` (기억한 목록에 Neon이 있으면 `gemini-4-neon-medium` / `high` 선택 가능)

## 3. 위임 실행 방법
`submit-task.ps1`로 제출할 때 반드시 **`@account: sub-auto`**와 기억한 가용 **`@model:`**을 명시합니다(주 계정 한도로 폴백하지 않고 `Sub1`/`Sub2` 중 해당 모델 지원 + 여유 한도 우선으로 자동 분산됩니다).

```powershell
$S = "$env:USERPROFILE\.samjil\delegate-agy\scripts"
@"
@cwd: <작업 폴더>
@account: sub-auto
@model: <기억한 Sub 가용 모델 ID>
@reason: <한 줄 위임 사유>
[1. Goal] 목표 (읽기 전용 / 파일 수정 명시)
[2. Spec] 대상 파일 경로, 변경 내용(AS-IS -> TO-BE)
[3. Verify] 검증 명령 및 보고 형식
"@ | powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "$S\submit-task.ps1" -NoWait
```

제출 후 `-Poll <ID> -CancelOnTimeout`으로 결과를 받아 변경 사항과 테스트를 검토한 뒤 사용자에게 보고합니다.
