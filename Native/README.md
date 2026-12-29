# naru studio

Apple Silicon, macOS 26 이상. [제품 명세](../product/README.md) · [M1 보존 기록](M1.md) · [주행 추론과 그래프](Inference.md) · [스트리밍 검증](Streaming.md) · [이전 검증](ProductChecks.md)

## 로컬 주행 열기

1. ⌘I로 주행 폴더, 외장 디스크의 폴더 또는 ZIP을 선택한다. 기본은 참조 방식이다. 설정에서 복사를 선택할 수 있다. ZIP은 관리 폴더에 추출한다. ZIP64와 압축 해제 후 20 GiB 초과 자료는 먼저 별도 폴더에 풀어 가져온다.
2. Library에서 주행을 더블클릭하거나 선택 후 ⌘O로 연다. Workbench로 전환하면 현재 영상과 신호가 먼저 나타난다. 필요한 구간은 원본에서 읽는다. 영상만 있는 주행은 촬영 시각 미확인 표시가 나오며 Library 길이 앞에 ≈ 기호가 붙는다. 기기가 없거나 카메라 하나가 빠져 있어도 보유한 자료를 열 수 있다.
3. 참조 가져오기는 파일 목록과 위치를 보존한다. 선택 작업에서 무결성 검사를 실행하면 원본의 첫 SHA-256을 기록하고 다음 검사부터 이 값과 비교한다. 검증 대기는 손상을 뜻하지 않는다. 날짜 열의 문서 아이콘은 파일 수정 일시를 뜻한다. 주행을 연 뒤 기기 기록 일시가 확인되면 정렬과 검색에도 반영한다. 다른 위치로 옮길 원본은 먼저 무결성 검사를 수행해 기준 해시를 저장한다. 경로가 바뀌면 다시 연결 명령으로 원본을 대조한다. 해시가 없을 때는 다른 폴더를 같은 기록으로 취급하지 않는다. 참조를 제거해도 원본은 남는다.
4. Workbench에서 ⌘F로 신호를 찾아 더블클릭하거나 그래프에 끌어 놓는다. Space로 재생하고 화살표 키로 프레임을 이동한다. 재생 막대 왼쪽 꺾쇠를 누르면 트랙과 분석·출력·반복 구간을 펼칠 수 있다. 시간축에서 분석 범위를 지정하고 신호 분석 도구로 통계와 Welch PSD를 확인하거나 CSV를 저장한다. 두 주행 선택 시 기준은 각 주행의 상대 시간이다. CAN 신호 변환에는 해당 차량에 맞는 DBC가 필요하다.
5. Studio에서 카메라와 수치를 배치한다. ⌘S로 구성을 저장하고 ⇧⌘S로 새 JSON에 저장한다. 파일 메뉴의 Studio 템플릿 열기로 다른 주행에 적용한다. 원본 영상은 문서에 포함되지 않는다. 출력 범위를 별도로 지정하고 MP4를 새 경로에 저장한다. 운전자 영상 등 민감한 레이어를 확인한 뒤 공유한다.

**패널 배치 → Mici 카메라**를 선택하거나 Road·Wide 패널에서 **Mici**를 켠다. 슬라이더 아이콘으로 차선·예상 경로·차량 등을 고른다. **추가 관측 정보 → 모델만**을 누르면 선행차 후보는 해당 촬영 프레임의 모델 기록만 사용한다. **기록된 모델 예측과 확률**에서 시점과 좌표를 확인할 수 있다. **장착 보정**은 같은 주행의 카메라, 주행 추론의 버드아이 배경과 Studio에 적용된다. Studio에서 **Mici 전방 카메라 추가**를 선택하거나 기존 전방 레이어에서도 켤 수 있다. 보정이나 동기화를 확인하지 못한 프레임은 원본 영상만 보여 준다.

전방 두 카메라의 노면을 함께 보려면 **카메라와 버드아이** 배치를 선택한다. **표시 항목**에서 차량, 진행 방향과 가감속, 상대가속도, 예상 경로와 차선을 선택한다. 카메라와 주행 추론에서 거리와 상대가속도는 차량 위에 각각 한 줄로 표시한다. 그래프의 **신호 추가**와 범례의 ×로 신호를 바꾸고 확대 중에는 **따라가기**를 켠다. 각 기호의 의미, 추정과 실제 관측의 구분, 동기화 및 검증 방법은 [주행 추론과 그래프](Inference.md)에 정리했다.

주행 추론에서 새 패널은 모델 후보를 표시한다. 저장된 배치를 바꾸려면 **표시 항목 → 차량은 모델 기록만 보기**를 선택한다. M 번호는 선행차 예측 순서다. 도로가 복잡해도 기록이 한 위치를 가리키면 아이콘 하나만 그린다. 하단 ⓘ에서 예측별 확률과 위치를 비교한다. Mac에서 영상을 다시 분석해 차량을 검출하지 않는다.

**패널 배치 → 주행 개요** 또는 **경로 지도** 패널을 연다. 경로를 클릭하면 해당 시점으로 이동한다. 같은 곳을 다시 지난 경우 시점을 선택한다. 손가락으로 확대하거나 드래그하고, 화살표로 현재 위치를 추적한다. 처음에 GPS가 없으면 경로 메뉴에서 **첫 GPS 위치로 이동**을 선택할 수 있다. 위치를 수신한 구간이 있어야 이 명령이 보인다.

- **자동**은 해당 시점의 GPS를 우선한다. GPS가 없고 유효한 기기 속도·자세 기록이 있으면 상대 경로를 표시한다. 상대 경로는 방위와 지리적 위치를 알 수 없으며 주행하면서 오차가 누적된다.
- **GPS 기록**은 위치 공백에 차량을 그리지 않는다. **Apple 지도**를 직접 켜고 확인하면 Apple 지도에 연결해 해당 지역의 배경을 불러온다. 위치 권한이나 Mac의 현재 위치는 사용하지 않는다. **경로만**을 선택하면 배경을 끈다.
- 지도는 Workbench의 탐색 도구다. 상대 경로에는 지도 배경을 적용하지 않으며 Studio 출력에 지도 타일을 포함하지 않는다.

기기 수집에는 인증된 adb 또는 Mac에서 신뢰할 수 있는 SSH 호스트와 키가 필요하다. 자동으로 인증을 우회하거나 기기에 프로그램을 설치하지 않는다. 공식 버전은 시작 시와 매일 서명된 업데이트를 확인한다. 설정에서 자동 확인과 다운로드를 끌 수 있다. 앱 메뉴의 업데이트 확인으로 직접 설치하거나 다음 종료 시 설치할 수 있다. 편집을 저장하고 재생과 작업을 마친 뒤 설치를 재개한다.

## 빌드

macOS 26 이상인 Apple Silicon Mac에 Xcode 26 이상, CMake와 Python 3을 준비한다. 저장소의 Native 디렉터리에서 실행한다. 최초 빌드는 버전과 SHA-256이 고정된 Sparkle, Cap’n Proto, Zstandard를 내려받는다. 스키마는 저장소의 Workers/RLogWorker/resources/schema에서 생성한다. 배포 앱은 Python과 별도 디코더 설치 없이 동작한다.

```sh
bash sparkle.sh
bash stream-sdk.sh
swift test
bash bundle.sh
open "dist/naru studio.app"
```

Python 기반 대조 검사와 네이티브 창 테스트에는 Python 3.12를 사용한다. 다음 명령은 실제 주행 원본을 쓰지 않는다.

```sh
python3.12 -m venv .build/env
source .build/env/bin/activate
grep -E '^(pycapnp|zstandard|Jinja2|MarkupSafe)==' ../Workers/RLogWorker/requirements-lock.txt > .build/oracle.txt
python -m pip install -r .build/oracle.txt
python -m unittest discover -s Decoder
python -m unittest discover -s Tests/Release
python Decoder/ui_smoke.py
```

저장소의 작은 압축 로그와 회색조 HEVC는 직접 생성한 테스트 전용 입력이다. HEVC의 각 프레임은 순번으로 밝기를 정한다. 단위 검사가 키 프레임을 넘나들며 디코딩한 픽셀을 대조하고, 창 검사는 같은 원본과 촬영 시각을 담은 로그를 함께 열어 영상이 진행되는지 확인한다. 필요할 때만 `python Decoder/make_stream_fixtures.py`, `python Decoder/make_inference_fixture.py`, `bash Decoder/make_video_fixture.sh`로 다시 만든다. 영상 재생성에는 libx265를 포함한 FFmpeg가 필요하다. 앱 실행, 빌드, CI에는 필요하지 않다.

실데이터 시험, 성능 측정 방법 및 제약은 [스트리밍 검증 기록](Streaming.md)에 정리했다.

## 공식 릴리스

VERSION이 유일한 원본이다. 0.x.y는 개발 중인 공식 버전이다. Git 태그는 v와 버전의 조합이며 앱 표시 버전은 VERSION과 같다. Apple 빌드 번호는 첫 성분이 양수가 되도록 (MAJOR+1).MINOR.PATCH로 변환한다. 각 성분 상한은 9998, 99, 99다. 새 버전마다 Changes에 같은 이름의 Markdown 파일을 작성한다. main에 통합하면 테스트와 네이티브 창 검사 후 미사용 상위 버전만 게시한다. 기존 시험판은 마지막 수동 마이그레이션이 필요하다.

Sparkle 2.11.0을 사용한다. 이전 ZIP 다운로드 코드는 제거했다. official 환경의 SPARKLE_PRIVATE_KEY는 키체인 계정 studio.narupilot.app의 전용 Ed25519 키와 대응한다. 공개키는 sparkle.pub에 있다. 패키지와 피드 서명이 모두 필수이며 검증 실패 만료를 비활성화했다. 동일 앱 식별자와 공식 arm64 다운로드 경로, 상위 버전만 허용한다. 자동 교체와 재시작은 Sparkle이 담당한다.

공식 빌드와 게시 후 재다운로드 검사에서 앱캐스트 XML과 배포 ZIP을 각각 `sparkle.pub`로 검증한다. ZIP과 appcast.xml이 같은 폴더에 있으면 `python3 release.py verify /path/to/assets`로 다시 확인할 수 있다. 이전 버전을 검증할 때만 마지막 인수로 0.2.2처럼 정확한 버전을 지정한다.

Apple 서명용 official 환경 Secret은 DEVELOPER_ID, SIGN_P12_BASE64, SIGN_P12_PASSWORD, APPLE_ID, APPLE_TEAM_ID, APPLE_APP_SPECIFIC_PASSWORD다. Developer ID Application 인증서와 개인 키가 들어 있는 암호화된 p12를 사용한다. 첫 공증 배포 전에 환경 변수 REQUIRE_APPLE=true를 지정해 인증서 누락 시 배포를 차단한다. 인증 정보가 전달되기 전에 빌드와 검사를 마친 동일한 배포본을 사용한다. 임시 키체인에서 Sparkle과 앱 코드를 서명하고 공증, 스테이플 후 Ed25519로 배포한다. Apple 인증 전 빌드는 임시 코드 서명을 사용한다.

## 브랜드 자산

앱 아이콘은 [narupilot 조직의 프로필 원본](https://github.com/narupilot/.github/blob/687a62884fb74b946e418b3c398c5aa6a509f30e/profile/assets/narupilot.svg)을 사용한다. 원본 narupilot.svg는 보존한다. Studio.svg는 선체와 선체 안쪽 경로를 그대로 사용하고 재생 기호를 돛으로, 하단 물결을 신호 파형으로 표현한다. AppIcon.swift에서 macOS 아이콘 여백, 마스크 및 해상도만 적용한다.
