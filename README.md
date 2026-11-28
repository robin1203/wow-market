# WoW 시세판 (KR)

한밤(Midnight) 재료의 한국 거래소 시세를 30분마다 확인해 기록하고, 그래프로 보여주는 개인용 사이트입니다.
PC를 켜둘 필요 없이 **GitHub Actions**(수집)와 **GitHub Pages**(웹페이지)가 무료로 돌려줍니다.

```
GitHub Actions (30분마다)            data 브랜치                  GitHub Pages
 Blizzard API에서 거래소 조회  ──▶  hourly/2026-11-28.csv  ──▶  https://내아이디.github.io/wow-market/
 추적 품목만 골라 요약                daily/2026-11.csv            (그래프 페이지)
                                      latest.json
```

---

## 처음 설정 (한 번만, 15분 정도)

### 1. Blizzard API 키 발급

1. https://develop.battle.net/access/clients 에 배틀넷 계정으로 로그인
2. **Create Client** 클릭
   - Client Name: 아무거나 (예: `wow-market`)
   - Redirect URLs / Service URL: 비워둬도 됩니다
   - Intended Use: `Personal auction price tracker` 정도로 적기
3. 만들어지면 나오는 **Client ID**와 **Client Secret**을 메모해 둡니다.
   Secret은 비밀번호와 같으니 다른 곳에 올리지 마세요.

### 2. GitHub 저장소 만들기

1. https://github.com 가입/로그인
2. 오른쪽 위 **+** → **New repository**
   - Repository name: `wow-market` (다른 이름도 됩니다)
   - **Public** 선택 (무료 계정에서 Pages를 쓰려면 공개여야 합니다. 시세 데이터만 공개되고 API 키는 공개되지 않습니다)
   - README 추가 등은 체크하지 말고 **Create repository**

### 3. 이 폴더 올리기

PowerShell에서 이 폴더로 이동한 뒤 아래를 순서대로 실행합니다. `내아이디`는 본인 GitHub 아이디로 바꾸세요.

```powershell
cd "$HOME\OneDrive\문서\wow_market"
git init -b main
git add .
git commit -m "처음 올림"
git remote add origin https://github.com/내아이디/wow-market.git
git push -u origin main
```

처음 push할 때 브라우저가 열리며 GitHub 로그인을 요청하면 승인하면 됩니다.

### 4. API 키를 GitHub에 등록 (Secrets)

저장소 페이지 → **Settings** → 왼쪽 **Secrets and variables** → **Actions** → **New repository secret**

| Name | Secret |
|---|---|
| `BLIZZARD_CLIENT_ID` | 1번에서 받은 Client ID |
| `BLIZZARD_CLIENT_SECRET` | 1번에서 받은 Client Secret |

두 개를 각각 등록합니다. 여기 넣은 값은 저장소가 공개여도 아무에게도 보이지 않습니다.

### 5. 첫 수집 실행

저장소 → **Actions** 탭 → 왼쪽 **시세 수집** → 오른쪽 **Run workflow** → 초록 버튼 **Run workflow**

1분쯤 뒤 초록 체크가 뜨면 성공입니다. 이때 `data` 브랜치가 자동으로 생깁니다.
이후로는 매시 7분, 37분쯤 자동으로 실행됩니다 (GitHub 사정으로 몇 분~수십 분 늦을 수 있습니다).

빨간 X가 뜨면 클릭해서 로그를 보세요. `401`이 보이면 4번의 키 값이 틀린 것입니다.

### 6. 웹페이지 켜기 (Pages)

저장소 → **Settings** → 왼쪽 **Pages**
- Source: **Deploy from a branch**
- Branch: **main** / **/(root)** → **Save**

1~2분 뒤 `https://내아이디.github.io/wow-market/` 에서 볼 수 있습니다. 즐겨찾기 해두세요.
처음에는 기록이 한두 개뿐이라 그래프가 비어 보이고, 몇 시간 지나면 선이 생깁니다.

---

## 품목 추가 / 삭제

### 방법 A: 이름으로 검색해서 추가 (추천)

페이지 오른쪽 위 **+ 품목 추가/삭제** 버튼을 누르면 (또는 Actions → **품목 추가/삭제**) → **Run workflow**

| 칸 | 예시 |
|---|---|
| 할 일 | `추가` / `삭제` / `검색만` |
| 아이템 이름 또는 item ID | `빛의 잠재력` 또는 `241308, 241309` |
| 분류 | `물약` |

- 이름은 일부만 써도 되고, **현재 거래소에 매물이 있는 품목만** 추가됩니다 (같은 이름의 퀘스트템이나 옛날 아이템이 섞이지 않게).
- 일치하는 게 12개를 넘으면 추가하지 않고 목록만 보여줍니다. 더 구체적으로 쓰거나 ID로 넣으세요.
- 실행이 끝난 뒤 그 실행을 클릭하면 **검색 결과 표**(ID, 이름, 현재 최저가)가 나옵니다. 뭘 넣을지 모를 때는 `검색만`으로 먼저 보세요.
- 품질 1/2 구분은 Wowhead에서 자동으로 찾아 붙입니다.

### 방법 B: items.json 직접 수정

GitHub에서 `items.json` 파일을 열고 연필 아이콘으로 수정한 뒤 **Commit changes**.
한 줄에 한 품목입니다.

```json
{"id": 241308, "name": "빛의 잠재력", "category": "물약", "rank": 1},
```

item ID는 Wowhead에서 아이템 페이지 주소의 `item=숫자` 부분입니다.
`rank`는 품질(1 또는 2)이고, 품질이 없는 품목은 빼도 됩니다.

> 로컬 폴더에서 수정해서 push하려면 먼저 `git pull`로 GitHub 쪽 변경(방법 A로 추가한 것)을 받아오세요.

---

## 페이지 보는 법

- **최저가**(초록 실선): 그 시각 거래소에서 가장 싼 1개의 가격
- **500개 평균**(주황 점선): 싼 매물부터 500개를 살 때의 평균 단가. 최저가 하나만 싸게 올라온 경우를 걸러서 볼 수 있습니다.
- 변동률(▲▼): 선택한 기간의 첫 기록 대비 현재 최저가. 빨강 = 올랐음, 초록 = 내렸음
- 24시간~30일은 30분~1시간 단위, 90일·1년은 하루 평균으로 그립니다.
- 카드를 누르면 큰 그래프와 기간 최저/최고/평균이 나옵니다. 큰 그래프는 드래그로 확대, 더블클릭으로 원래대로.

### 상세 화면의 지표

| 지표 | 뜻 | 쓰는 곳 |
|---|---|---|
| 시장가 | 가장 싼 15~30% 물량의 평균. 최저가 한두 개에 흔들리지 않음 (TSM 시장가와 비슷한 방식) | 평소 가격 판단 |
| 500개 / 1000개 평균 | 싼 것부터 그 수량만큼 살 때의 평균 단가 | 실제 매입 비용 |
| 최저가 +5% 이내 수량 | 최저가 근처에 쌓인 물량 ("벽") | 팔 때 내 앞에 얼마나 있는지 |
| 하루 판매 추정 | 스냅샷 사이에 사라진 싼 매물로 계산한 **하한값** | 물품끼리 회전 속도 비교 |

하루 판매 추정은 정확한 판매량이 아닙니다. 두 스냅샷 사이(약 1시간)에 올라왔다가 바로 팔린 물량은 API에 한 번도 보이지 않기 때문입니다. "A가 B보다 3배 잘 팔린다" 같은 비교용으로 보세요.
판매량을 추정하려면 직전 스냅샷의 매물 목록이 필요한데, 이건 저장소가 아니라 GitHub Actions 캐시에 보관합니다 (공개되지 않고, 기록도 쌓이지 않습니다).

### 저장되는 값 (data 브랜치)

`hourly/날짜.csv` 한 줄 = 한 스냅샷의 한 품목. 가격 단위는 코퍼(1골드 = 10000)입니다.

| 열 | 내용 |
|---|---|
| `min` | 최저가 |
| `p100` `p500` `p1000` `p5000` | 싼 것부터 N개 살 때의 평균 단가 (매물이 N개보다 적으면 빈칸, p500만 예외로 전체 평균) |
| `mv` | 시장가 |
| `qty` `n` | 전체 수량 / 매물 건수 |
| `w5` `w10` | 최저가 +5% / +10% 이내 수량 |
| `sold` | 직전 스냅샷 이후 팔린 것으로 추정되는 수량 (하한값) |
| `add` | 직전 스냅샷 이후 새로 올라온 수량 |
| `gone` | 직전 스냅샷 이후 사라진 수량 (판매 + 취소 + 만료) |

`daily/월.csv`는 하루 단위 요약입니다 (최저/최고/평균, 하루 판매 합계 등).

## 데이터 용량

품목 66개 기준으로 하루 약 70KB, 1년에 약 26MB(압축 전)입니다. GitHub 권장 한도(1GB)까지 한참 여유가 있습니다.
데이터는 `data` 브랜치에만 쌓이므로 `main` 브랜치(코드)는 깨끗하게 유지됩니다.

## 알아둘 점

- **60일 규칙**: 공개 저장소는 60일 동안 활동이 없으면 GitHub가 예약 실행을 멈출 수 있습니다.
  멈췄다면 Actions → 시세 수집 → **Enable workflow**를 누르면 됩니다. 페이지 상단 상태 점이 빨갛게 되면 확인해 보세요.
- Blizzard가 거래소 데이터를 약 1시간마다 갱신하므로 하루 기록은 보통 24회 안팎입니다. 같은 스냅샷은 중복 저장하지 않습니다.
- API 키를 바꾸려면 4번의 Secret만 다시 등록하면 됩니다.

## 내 PC에서 미리 보기 (선택)

API 키 없이 가짜 데이터로 화면을 확인할 수 있습니다.

```powershell
python scripts/dev_mock.py
python -m http.server 8000
```

브라우저에서 http://localhost:8000 을 엽니다. 가짜 데이터는 `data/` 폴더에 생기고 GitHub에는 올라가지 않습니다.

## 파일 구성

| 파일 | 역할 |
|---|---|
| `items.json` | 추적할 품목 목록 |
| `index.html`, `assets/` | 그래프 페이지 |
| `scripts/collect.py` | 거래소 조회 → 요약 → 저장 |
| `scripts/manage_items.py` | 품목 검색/추가/삭제 |
| `scripts/wowapi.py` | Blizzard API 호출 |
| `scripts/dev_mock.py` | 로컬 테스트용 가짜 데이터 |
| `.github/workflows/collect.yml` | 30분마다 수집 |
| `.github/workflows/manage-items.yml` | 품목 추가/삭제 버튼 |
