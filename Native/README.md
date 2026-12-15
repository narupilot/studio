# naru studio · 0.2 프리뷰

Apple Silicon, macOS 26 이상. [제품 명세](../product/README.md) · [M1 보존 기록](M1.md) · [검증과 제약](ProductChecks.md)

## 로컬 주행 열기

1. ⌘I로 주행 폴더, 외장 디스크의 폴더 또는 ZIP을 선택한다. 기본은 참조 방식이다. 설정에서 복사를 선택할 수 있다. ZIP은 관리 폴더에 추출한다. ZIP64와 압축 해제 후 20 GiB 초과 자료는 먼저 별도 폴더에 풀어 가져온다.
2. Library에서 주행을 선택하고 ⌘O로 연다. 최초 열기에서 로그 색인에 시간이 걸린다. 작업 센터에서 실패 원인을 확인한다. 원본 디스크를 분리하면 다시 연결하거나 위치를 재지정한다. 카탈로그 참조 제거는 원본을 지우지 않는다.
3. Workbench에서 신호를 검색해 그래프에 추가한다. 시간축에서 분석 범위를 지정하고 신호 분석 도구로 통계와 Welch PSD를 확인하거나 CSV를 저장한다. 두 주행 선택 시 기준은 각 주행의 상대 시간이다. CAN 신호 변환에는 해당 차량에 맞는 DBC가 필요하다.
4. Studio에서 카메라와 수치를 배치한다. ⌘S로 구성을 저장하고 ⇧⌘S로 새 JSON에 저장한다. 파일 메뉴의 Studio 템플릿 열기로 다른 주행에 적용한다. 원본 영상은 문서에 포함되지 않는다. 출력 범위를 별도로 지정하고 MP4를 새 경로에 저장한다. 운전자 영상 등 민감한 레이어를 확인한 뒤 공유한다.

기기 수집에는 인증된 adb 또는 Mac에서 신뢰할 수 있는 SSH 호스트와 키가 필요하다. 자동으로 인증을 우회하거나 기기에 프로그램을 설치하지 않는다. 설정에서 GitHub 업데이트 확인을 켤 수 있다. 검증한 ZIP을 Finder에서 열어 직접 설치한다.

## 빌드

저장소 루트는 레거시 연구 코드다. 아래 명령은 Native에서 실행한다. 빌드 도구는 Xcode 26 이상과 arm64 Python 3.12다. 배포 앱에는 디코더를 포함한다.

```sh
python3.12 -m venv .build/env
source .build/env/bin/activate
python -m pip install -r ../Workers/RLogWorker/requirements-lock.txt
python -m unittest discover -s Decoder
swift test
bash bundle.sh
python Decoder/ui_smoke.py
open "dist/naru studio.app"
```

제품 브랜치와 main의 push에서 CI 성공 후 preview 태그로 배포하고 다시 내려받아 SHA-256과 ZIP을 확인한다. 기본은 임시 서명이다. 로컬 키체인에 인증서를 등록한 뒤 DEVELOPER_ID와 NOTARY_PROFILE을 설정해 bundle.sh를 실행하면 강화 런타임 서명과 공증을 요청한다. 공개 저장소에 키나 원본을 넣지 않는다. 배포본은 아직 정식 서명·공증 검증 전이다.
