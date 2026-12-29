# naru studio

comma 및 openpilot 계열의 주행 원본에서 영상과 신호를 함께 보고, 분석하고, 편집한 장면을 영상으로 저장하는 macOS 앱입니다. Apple Silicon과 macOS 26 이상이 필요합니다.

[정식 릴리스](https://github.com/narupilot/studio/releases/latest) · [사용법과 빌드](Native/README.md) · [주행 추론과 그래프](Native/Inference.md) · [스트리밍 구조와 실측](Native/Streaming.md) · [버전별 변경사항](Native/Changes)

- **Library**에서 폴더와 외장 디스크의 원본을 참조하거나 복사합니다. ZIP도 가져올 수 있습니다.
- **Workbench**에서 카메라와 그래프를 같은 시각으로 탐색합니다. Road·Wide 패널에서 **Mici**를 켜면 원본 시야에 맞춰 차선과 경로, 선행차가 표시됩니다. 장착 보정은 주행 추론의 버드아이와 공유합니다. 그래프에 신호를 추가하거나 제거할 수 있습니다. 구간 통계와 주파수 분석도 지원합니다. 주행 추론에서 기기가 기록한 선행차 후보를 확인하고, 주행 개요에서 경로 위의 시점으로 이동할 수 있습니다.
- **Studio**에서 카메라와 그래프, 수치, 텍스트를 배치합니다. 미리보기와 MP4 출력은 같은 장면을 사용합니다.

주행 데이터는 로컬에서 처리합니다. 원본을 변경하거나 기기에 전용 소프트웨어를 설치하지 않습니다. 기기에서 직접 가져오려면 사용자가 인증한 연결이 필요합니다. 차량 영상, GPS, 운전자 카메라 등 개인정보가 포함된 자료를 공유하기 전에 내용을 확인하세요. 경로는 기본적으로 오프라인에서 그립니다. Apple 지도 배경은 해당 주행에서 사용자가 요청한 뒤에만 지도 영역을 불러옵니다.

## 개발

현행 앱과 공식 버전의 기준은 [Native](Native) 패키지와 [Native/VERSION](Native/VERSION)입니다. 공식 릴리스는 main 변경을 검증하고 아직 발행되지 않은 상위 버전에 대해서만 생성합니다. 업데이트 서명과 Apple의 배포 인증에 대한 자세한 내용은 [배포 안내](Native/README.md#공식-릴리스)에 있습니다.

[제품 설계](product/README.md) · [이전 검증 기록](Native/ProductChecks.md) · [초기 조사](docs/m0/README.md) · [Route 31/32 분석 근거](docs/route31-32-validation.md)

기존 루트 Swift 패키지와 과거 조사 문서는 연구 이력을 위해 보존합니다. 현재 배포되는 앱의 빌드·테스트는 Native 디렉터리를 사용하세요.
