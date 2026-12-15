# naru studio · M1

[제품 기준](../product/README.md) · [조작법 및 인수 시나리오](Interactions.md) · [실행 검증](Verification.md)

M0 조건부 승인 이후의 독립 SwiftPM 앱이다. 이 브랜치에서는 **Native**를 빌드한다. 저장소 루트의 패키지는 이전 연구 재현용으로 남아 있다. main, legacy/pre-naru-studio, legacy-pre-naru-studio는 0c41d3a, codex/naru-studio-m0는 227f145가 기준이다. M1은 후자에서 분기했다.

## 실행

Apple Silicon에서 Xcode 26 이상과 macOS 26 이상을 대상으로 한다. 외부 런타임 의존성은 없다. Swift 6 도구 체인의 Swift 5 언어 모드를 사용한다.

```sh
cd Native
swift test
bash bundle.sh
open "dist/naru studio.app"
```

빌드는 로컬 ad hoc 서명과 ZIP을 만든다. 개발자 배포 서명 및 공증은 하지 않는다. GitHub Actions는 macos-26에서 API 검사, 테스트, 빌드, ZIP 업로드 순으로 구성했다.

**첫 탐색** · Library 첫 행을 더블클릭하고 ⌘Return으로 카메라를 확대해 본다. 복원 후 배치 메뉴에서 주행 개요를 선택한다. 그래프에서 분석 범위를 지정하고 ⌘3으로 전환해 가속도 계기를 추가한다. 레이어를 끌고 핸들을 조작한 뒤 눈 아이콘으로 미리 본다. Esc로 복귀한다. 창마다 독립적인 테스트 목록을 갖는다. 플라스크 메뉴의 목록 초기화는 해당 창의 합성 메타데이터를 교체한다.

## ADR 01 · 네이티브 계층

최소 macOS 26을 채택했다. 구형 macOS 스타일로의 분기와 모조 유리 유지 비용을 피하고 네이티브 조작층과 콘텐츠의 대비를 OS에 맡긴다. [Liquid Glass](https://developer.apple.com/documentation/TechnologyOverviews/liquid-glass)와 [도입 지침](https://developer.apple.com/documentation/TechnologyOverviews/adopting-liquid-glass)에 따라 WindowGroup, NavigationSplitView, toolbar, segmented Picker, searchable, inspector, Menu, popover, sheet를 사용한다. SwiftUI 창에서 직접 제공하는 그룹 및 스크롤 경계 동작을 유지했다. [AppKit 2025](https://developer.apple.com/videos/play/wwdc2025/310/)와 [2026](https://developer.apple.com/videos/play/wwdc2026/289/)을 검토하고 AppKit 사용을 창, 입력, 저장 대화상자 등으로 제한했다.

[Materials](https://developer.apple.com/design/human-interface-guidelines/materials)와 [사용자 정의 뷰](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views)를 기준으로 캔버스 도구에 GlassEffectContainer와 .glass, 카메라 초기화에 .glass, 빈 세션 버튼에 .glassProminent를 사용한다. 영상과 트랙에는 효과를 적용하지 않는다. GlassProbe.swift의 glassEffect, glassEffectID, glassEffectUnion, NSGlassEffectView, NSGlassEffectContainerView는 가용성 확인 전용이다.

## ADR 02 · 상태 수명

앱이 Jobs, 창이 Session을 소유한다. 작업공간별로 선택한 측면 패널 표시 상태를 창 안에서 유지한다. 좁은 창에서는 콘텐츠를 우선하고 양쪽 검사 영역의 동시 표시를 제한한다. 활성 화면만 생성한다. RouteClock이 주행 시각, 가시 범위와 세 종류의 구간을 분리하고 TimeAxis가 그래프와 트랙을 변환한다. 재생은 단조 시간의 경과량을 읽는다. 화면 전환은 새 주행을 열지 않는다. Library로 복귀하면 시각을 유지하고 일시 정지한다.

Workbench는 분할 트리와 패널 사전, Studio는 1920×1080 문서와 별도 편집 이력을 쓴다. 고정 좌표 문서를 분석 패널과 합치면 창 크기가 출력에 영향을 줄 수 있다. CanvasTransform은 문서 중심 좌표를 화면의 포인트로 바꾸고 100%에서 backing scale로 나눈다. 미리보기는 같은 객체를 사용하며 도구와 선택 표시를 제외한다. 출력 픽셀 변환만 단위 검사했고 인코더는 연결하지 않았다.

## ADR 03 · 합성 경계

실제 원본 접근과 별개로 재현할 수 있게 카탈로그 ID로 상태를 정하고, 시간 함수로 신호와 벡터 도로를 만든다. 1번은 480초, 2번은 4200초다. 3번 GPS 없음, 11번 연결 끊김, 13번 영상 누락, 17번 손상, 19번 미동기화를 재현한다. 226.8–244.8초 속도는 결측이다. 비교 곡선은 공통 기준에 수학적 변화를 준 테스트 신호다. 테스트 작업은 40단계의 명시적 시뮬레이션이며 완료 콜백에서만 카탈로그를 갱신한다. 실제 저장소, 기기, 사용자의 원본을 변경하지 않는다.

## 자동 사전 릴리스

[Actions](https://github.com/narupilot/studio/actions)에서 브랜치 push와 PR을 검사한다. macos-26 표준 arm64 러너가 테스트를 통과하면 ZIP과 SHA256SUMS를 3일 보관한다. codex/naru-studio-m1과 이 워크플로가 포함된 main의 push에서만 별도 Ubuntu 작업이 체크섬을 확인하고 [Releases](https://github.com/narupilot/studio/releases)에 해당 커밋의 m1-preview-실행ID를 게시한다. PR과 실패한 빌드는 게시하지 않는다. 같은 실행을 재시도하면 기존 태그의 커밋 및 첨부 파일을 확인한다.

두 파일을 같은 디렉터리에 받은 뒤 `shasum -a 256 -c SHA256SUMS`로 확인한다. 체크섬은 파일 손상 확인용이며 개발자 서명을 대체하지 않는다.
