# naru studio

Apple Silicon, macOS 26 이상. [제품 명세](../product/README.md) · [M1 보존 기록](M1.md) · [검증과 제약](ProductChecks.md)

## 로컬 주행 열기

1. ⌘I로 주행 폴더, 외장 디스크의 폴더 또는 ZIP을 선택한다. 기본은 참조 방식이다. 설정에서 복사를 선택할 수 있다. ZIP은 관리 폴더에 추출한다. ZIP64와 압축 해제 후 20 GiB 초과 자료는 먼저 별도 폴더에 풀어 가져온다.
2. Library에서 주행을 선택하고 ⌘O로 연다. 최초 열기에서 로그 색인에 시간이 걸린다. 작업 센터에서 실패 원인을 확인한다. 원본 디스크를 분리하면 다시 연결하거나 위치를 재지정한다. 카탈로그 참조 제거는 원본을 지우지 않는다.
3. Workbench에서 신호를 검색해 그래프에 추가한다. 시간축에서 분석 범위를 지정하고 신호 분석 도구로 통계와 Welch PSD를 확인하거나 CSV를 저장한다. 두 주행 선택 시 기준은 각 주행의 상대 시간이다. CAN 신호 변환에는 해당 차량에 맞는 DBC가 필요하다.
4. Studio에서 카메라와 수치를 배치한다. ⌘S로 구성을 저장하고 ⇧⌘S로 새 JSON에 저장한다. 파일 메뉴의 Studio 템플릿 열기로 다른 주행에 적용한다. 원본 영상은 문서에 포함되지 않는다. 출력 범위를 별도로 지정하고 MP4를 새 경로에 저장한다. 운전자 영상 등 민감한 레이어를 확인한 뒤 공유한다.

기기 수집에는 인증된 adb 또는 Mac에서 신뢰할 수 있는 SSH 호스트와 키가 필요하다. 자동으로 인증을 우회하거나 기기에 프로그램을 설치하지 않는다. 공식 버전은 시작 시와 매일 서명된 업데이트를 확인한다. 설정에서 자동 확인과 다운로드를 끌 수 있다. 앱 메뉴의 업데이트 확인으로 직접 설치하거나 다음 종료 시 설치할 수 있다. 편집을 저장하고 재생과 작업을 마친 뒤 설치를 재개한다.

## 빌드

저장소 루트는 레거시 연구 코드다. 아래 명령은 Native에서 실행한다. 빌드 도구는 Xcode 26 이상과 arm64 Python 3.12다. 배포 앱에는 디코더를 포함한다.

```sh
python3.12 -m venv .build/env
source .build/env/bin/activate
python -m pip install -r ../Workers/RLogWorker/requirements-lock.txt
python -m unittest discover -s Decoder
bash sparkle.sh
swift test
bash bundle.sh
python Decoder/ui_smoke.py
open "dist/naru studio.app"
```

## 공식 릴리스

VERSION이 유일한 원본이다. 0.x.y는 개발 중인 공식 버전이다. Git 태그는 v와 버전의 조합이며 앱 표시 버전은 VERSION과 같다. Apple 빌드 번호는 첫 성분이 양수가 되도록 (MAJOR+1).MINOR.PATCH로 변환한다. 각 성분 상한은 9998, 99, 99다. 새 버전마다 Changes에 같은 이름의 Markdown 파일을 작성한다. main에 통합하면 테스트와 네이티브 창 검사 후 미사용 상위 버전만 게시한다. 기존 시험판은 마지막 수동 마이그레이션이 필요하다.

Sparkle 2.11.0을 사용한다. 이전 ZIP 다운로드 코드는 제거했다. official 환경의 SPARKLE_PRIVATE_KEY는 키체인 계정 studio.narupilot.app의 전용 Ed25519 키와 대응한다. 공개키는 sparkle.pub에 있다. 패키지와 피드 서명이 모두 필수이며 검증 실패 만료를 비활성화했다. 동일 앱 식별자와 공식 arm64 다운로드 경로, 상위 버전만 허용한다. 자동 교체와 재시작은 Sparkle이 담당한다.

Apple 서명용 official 환경 Secret은 DEVELOPER_ID, SIGN_P12_BASE64, SIGN_P12_PASSWORD, APPLE_ID, APPLE_TEAM_ID, APPLE_APP_SPECIFIC_PASSWORD다. Developer ID Application 인증서와 개인 키가 들어 있는 암호화된 p12를 사용한다. 첫 공증 배포 전에 환경 변수 REQUIRE_APPLE=true를 지정해 인증서 누락 시 배포를 차단한다. 임시 키체인에서 PyInstaller와 앱 내부 코드를 서명하고 공증, 스테이플 후 Ed25519로 배포한다. Apple 인증 전 빌드는 임시 코드 서명을 사용한다.

## 브랜드 자산

앱 아이콘은 [narupilot 조직의 프로필 원본](https://github.com/narupilot/.github/blob/687a62884fb74b946e418b3c398c5aa6a509f30e/profile/assets/narupilot.svg)을 사용한다. 원본 narupilot.svg는 보존한다. Studio.svg는 선체와 선체 안쪽 경로를 그대로 사용하고 재생 기호를 돛으로, 하단 물결을 신호 파형으로 표현한다. AppIcon.swift에서 macOS 아이콘 여백, 마스크 및 해상도만 적용한다.
