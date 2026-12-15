# naru studio
> **현재 제품** · [Native 빌드와 사용법](Native/README.md) · [검증 보고서](Native/ProductChecks.md). 아래 루트 패키지 문서는 기존 연구 기록입니다.


comma 기기의 주행 데이터를 수집·관리·분석·시각화하고, 사용자가 구성한 영상 캔버스를 결정론적으로 내보내기 위한 네이티브 macOS 워크스테이션입니다.

공식 저장소는 [`narupilot/studio`](https://github.com/narupilot/studio)입니다. 제품 핵심 구현은 네이티브 Swift 패키지와 로컬 주행 기록 라이브러리(Route Library)에서 시작하며, 파서 런타임과 카메라·타임라인 작업은 별도 트랙으로 진행합니다.

## 아키텍처 및 구현 현황

초기 M0 조사와 현재 의존성 결정은 [M0 조사 문서](docs/m0/README.md)에 정리되어 있습니다. 기존 로컬 Codex 작업 디렉터리의 Route 31/32 근거는 [Route 31/32 검증](docs/route31-32-validation.md)에 요약되어 있습니다. 첫 Swift 핵심 구현은 로컬 폴더와 ZIP 입력의 목록을 작성하고, 표준 주행 기록 라이브러리(Canonical Route Library)를 영속 저장하며, 공통 Route 타임라인과 재생 위치 계약을 정의합니다. 제품 핵심 구현은 로컬 Route 입력을 기반으로 진행하며, 기기 데이터 수집은 [병렬 개발 계획](docs/development-plan.md)의 독립 트랙입니다. 실제 comma four ALT USB 프로토콜 및 처리량은 아직 검증하지 않았습니다. 기존 Route 분석은 카메라 디코딩이나 영상·로그 동기화를 입증하지 않습니다.

현재 설치 가능한 구현은 로컬 폴더·ZIP 인벤토리, 영속적인 Route 카탈로그, 내장 스트리밍 RLOG/QLOG 이벤트 요약 및 지원되는 로컬 컨테이너 파일의 AVFoundation 재생을 제공합니다. 범용 신호 탐색, 앱 내 CAN/DBC 디코딩, Route에 동기화된 텔레메트리 재생, 편집 가능한 레이아웃 및 영상 내보내기는 아직 구현하지 않았습니다. 정확한 제한과 빌드 방법은 [설치 및 현재 지원 범위](docs/installing.md)를 참고하세요.

## 제품명

- 제품명: `naru studio`
- 공식 저장소명: `studio`
- 기존 macOS 표시 이름: `Comma Dash Cam` (앱 리브랜딩 미완료)

## 제품 경계

- Swift와 SwiftUI를 우선 사용하며, 검증된 경우에만 AppKit, Metal 또는 C/C++를 사용합니다.
- 모든 데이터 처리는 기본적으로 로컬에서 이루어지며 원본 파일은 변경하지 않습니다.
- 기기 접근은 읽기 전용입니다. 기기에 소프트웨어를 설치하거나 openpilot 및 포크 설정을 변경하지 않습니다.
- 미리보기와 영상 내보내기는 동일한 레이아웃 문서 및 렌더링 의미 체계를 공유합니다.
- openpilot 스키마, DBC 정의 및 승인된 범용 라이브러리는 출처 및 라이선스 고지를 유지하는 조건으로 사용할 수 있습니다. 다른 애플리케이션의 소스코드를 조합하거나 포크하지 않습니다.
