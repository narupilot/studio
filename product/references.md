## M0 비교 UX 근거

공식 문서에서 확인한 동작과 naru studio 설계 제안을 구분했다. 화면과 단축키는 버전·플랫폼에 따라 달라질 수 있다.

| 사례 | 문서에서 확인한 패턴 | naru 적용 제안 |
|---|---|---|
| Final Cut Pro | 브라우저·뷰어·타임라인·사이드바·인스펙터를 한 창에 두고 일부를 표시/숨김한다. Mac에서 Command-1/2/3은 브라우저/타임라인/뷰어에 포커스, Command-4는 인스펙터 표시 전환이다. [창 배치](https://support.apple.com/guide/final-cut-pro/ver2a27194eb/mac) · [단축키](https://support.apple.com/guide/final-cut-pro/ver90ba5929/mac) | Library에서 선택한 주행을 Workbench에 열고 탐색 목록·중앙 뷰어·하단 시간축·우측 선택 항목을 유지한다. 패널 포커스와 표시 전환을 별도 명령으로 제공한다. |
| Motion | 프로젝트의 레이어 목록, 비디오 타임라인, 키프레임 편집기와 인스펙터를 별도로 열 수 있다. Command-7/8은 비디오 타임라인/키프레임 편집기 표시 전환이다. I/O는 재생 범위 또는 선택 객체의 시작/끝 표시다. [창 단축키](https://support.apple.com/guide/motion/motnab573cc9/mac) · [타임라인 단축키](https://support.apple.com/guide/motion/motn192e414e/mac) | Workbench의 선택 구간과 Studio 출력 범위를 명시적으로 표시한다. 구간을 표시해도 원본 주행을 변경하지 않으며 출력 시 범위를 확인한다. |
| Logic Pro | 트랙 영역에서 인스펙터는 선택한 리전과 트랙의 파라미터를 표시하며 작업 영역의 키 포커스에 따라 내용이 바뀐다. 트랙에서 좌우 화살표는 이전/다음 리전 선택이다. [인스펙터](https://support.apple.com/guide/logicpro/lgcpe9cc3b1d/mac) · [트랙 단축키](https://support.apple.com/guide/logicpro/main-window-tracks-lgcpb99be9c5/mac) | 선택한 이벤트와 트랙의 속성을 구분하고 인스펙터 제목에 선택 대상을 표시한다. 입력 필드와 타임라인의 키보드 포커스가 충돌하지 않게 한다. |
| DaVinci Resolve | Cut 페이지는 미디어 풀·뷰어·타임라인을 제공한다. 미디어를 선택·스크럽하거나 뷰어에서 열고 편집 버튼 또는 드래그로 타임라인에 넣는다. 페이지별 작업 공간이 구분된다. [19.1 참조 매뉴얼](https://documents.blackmagicdesign.com/UserManuals/DaVinci_Resolve_19_Reference_Manual.pdf#page=26) | Library → Workbench → Studio 이동 시 주행 ID·선택 시점·구간을 전달한다. Studio에는 선택 구간을 출력 항목으로 추가하고 미리보기와 내보내기를 제공한다. |
| Foxglove | 패널을 배치하고 설정을 레이아웃으로 저장·공유한다. 왼쪽 사이드바는 패널 설정·토픽·문제를, 오른쪽은 변수·스크립트·성능을 제공한다. 재생 시각이 여러 패널의 상태를 연결하며 Plot의 현재 시각은 세로선으로 표시된다. [화면](https://docs.foxglove.dev/docs/visualization) · [재생](https://docs.foxglove.dev/docs/visualization/playback) · [Plot](https://docs.foxglove.dev/docs/visualization/panels/plot) · [레이아웃](https://docs.foxglove.dev/docs/visualization/layouts) | 영상·지도·신호·이벤트를 공통 재생 시각에 연결한다. 패널 설정은 선택 맥락을 유지하고, 시각 기준과 데이터 누락을 표시한다. 패널 구성 저장은 후속 범위로 검토한다. |
| PlotJuggler | 공식 저장소는 신호를 시계열/XY 플롯에 드래그하고 이벤트를 확대하며 여러 기록을 정렬·비교하고 레이아웃과 변환을 저장하는 흐름을 설명한다. [공식 저장소](https://github.com/PlotJuggler/PlotJuggler) · [예제](https://plotjuggler.io/examples/) | 신호 검색에서 플롯 추가, 확대, 전체 범위 복귀를 제공한다. M0에는 단일 주행 탐색을 우선하고 여러 주행 정렬은 별도 검토한다. |
| comma connect | 주행 목록에서 주행을 선택하면 경로와 사용 가능한 카메라 영상을 볼 수 있다. 지원 공유에는 route 이름 또는 링크를 복사할 수 있다. [공식 지원](https://comma.ai/support/what-is-comma-connect) · [주행 API](https://api.comma.ai/) | Library에서 날짜·주행 길이·미리보기·자료 가용성을 보여주고 주행 상세를 Workbench로 연결한다. 주행 링크 공유 권한은 별도로 확인한다. |

### M0 설계 및 검증 제안

- Library는 주행 검색·정렬·선택과 데이터 가용성 확인에 집중한다. Workbench는 영상/지도/신호/이벤트를 한 분석 화면에서 열고 선택 이벤트의 시각·출처·값을 인스펙터에 표시한다. Studio는 출력 범위·포함 자료·형식 확인과 내보내기 상태를 담당한다.
- 단일 재생 시각, 호버 시각, 선택 구간은 서로 구분한다. 플롯 클릭은 재생 시각을 이동하고 이벤트 클릭은 해당 시각으로 이동한다. 구간 시작/끝 지정과 전체 범위 복귀를 제공한다. 샘플이 없는 시각은 마지막 샘플의 시각 또는 데이터 없음으로 표기한다.
- 로딩·부분 데이터·빈 결과·실패·재시도·출력 대기/진행/완료/실패를 구분한다. 영상이나 신호 일부가 없어도 다른 패널 탐색은 유지한다.
- 단축키는 naru 제안으로 Space 재생/일시정지, 좌우 화살표 시간 이동, I/O 구간 지정, 패널 포커스 명령을 검토한다. 입력 중에는 전역 키를 가로채지 않고 메뉴에 키를 표시한다. 실제 프레임 이동 단위와 브라우저 충돌은 구현 시 검증한다.
- 확인 범위는 공식 문서와 공식 저장소다. 각 제품을 직접 실행해 화면·키 동작을 검증하지 않았다. comma connect의 상세 타임라인 조작, 내부 상태 및 접근 권한 구현은 확인되지 않았다.
