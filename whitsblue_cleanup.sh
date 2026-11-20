#!/usr/bin/env bash
# whitsblue.co.kr 글 정리 스크립트 (초안, 아직 실행 안 함)
# - Cloudways 서버의 whitsblue.co.kr 애플리케이션 폴더에서만 동작한다.
# - 매 배치 전에 대상 사이트 URL과 DB 이름을 다시 확인하고, 다르면 즉시 중단한다.
# - 기본 동작은 휴지통 이동(복구 가능). 완전 삭제는 별도 단계(purge)로만, 명시적으로 실행.
#
# 사용법:
#   ./whitsblue_cleanup.sh check   <WP경로>                  # 대상 확인만 (읽기 전용)
#   ./whitsblue_cleanup.sh plan    <WP경로> keep_ids.txt     # 삭제 후보 수 계산 (읽기 전용)
#   ./whitsblue_cleanup.sh trash   <WP경로> keep_ids.txt 5000 # 후보 중 다음 5000건을 휴지통으로
#   ./whitsblue_cleanup.sh restore <WP경로> trashed_batch_N.txt # 해당 배치를 휴지통에서 복구
#   ./whitsblue_cleanup.sh purge   <WP경로> trashed_batch_N.txt # (승인 후에만) 배치 완전 삭제 + 첨부 이미지 삭제
#
# 비밀번호·키는 출력하지 않는다. wp-cli가 wp-config.php에서 DB 접속 정보를 직접 읽는다.
set -euo pipefail

EXPECTED_URL="https://whitsblue.co.kr"
FORBIDDEN_HOST="moon.whitsblue.co.kr"

cmd="${1:?명령 필요}"; WP="${2:?WordPress 경로 필요}"; shift 2
wpc() { wp --path="$WP" --skip-plugins --skip-themes "$@"; }

guard() {
  local url db
  url="$(wpc option get siteurl)"
  db="$(wpc config get DB_NAME)"
  if [[ "$url" != "$EXPECTED_URL" ]]; then
    echo "중단: siteurl=$url (기대값 $EXPECTED_URL)" >&2; exit 1; fi
  if [[ "$url" == *"$FORBIDDEN_HOST"* ]]; then
    echo "중단: moon 사이트로 보임" >&2; exit 1; fi
  echo "대상 확인: siteurl=$url  DB=$db  path=$WP"
}

case "$cmd" in
  check)
    guard
    echo "글(publish) 수: $(wpc post list --post_type=post --post_status=publish --format=count)"
    echo "고정 페이지 수: $(wpc post list --post_type=page --post_status=any --format=count)"
    echo "휴지통 글 수:   $(wpc post list --post_type=post --post_status=trash --format=count)"
    ;;
  plan)
    keep="${1:?keep_ids.txt 필요}"; guard
    wpc post list --post_type=post --post_status=publish --field=ID --orderby=ID --order=ASC > all_post_ids.txt
    sort -u "$keep" > .keep.sorted
    sort -u all_post_ids.txt | comm -23 - .keep.sorted > delete_candidates.txt
    echo "전체 공개 글: $(wc -l < all_post_ids.txt)  남김: $(wc -l < .keep.sorted)  삭제 후보: $(wc -l < delete_candidates.txt)"
    ;;
  trash)
    keep="${1:?keep_ids.txt 필요}"; size="${2:-5000}"; guard
    [[ -s delete_candidates.txt ]] || { echo "먼저 plan 실행" >&2; exit 1; }
    n=$(( $(ls trashed_batch_*.txt 2>/dev/null | wc -l) + 1 ))
    # 이미 휴지통으로 보낸 ID는 제외
    cat trashed_batch_*.txt 2>/dev/null | sort -u > .done.sorted || true
    sort -u delete_candidates.txt | comm -23 - .done.sorted | grep -vxFf "$keep" | head -n "$size" > "trashed_batch_$n.txt"
    [[ -s "trashed_batch_$n.txt" ]] || { echo "남은 후보 없음"; rm -f "trashed_batch_$n.txt"; exit 0; }
    echo "배치 $n: $(wc -l < trashed_batch_$n.txt)건 휴지통 이동"
    # --force 없이 delete = 휴지통 이동 (복구 가능)
    xargs -n 200 wp --path="$WP" --skip-plugins --skip-themes post delete < "trashed_batch_$n.txt" > /dev/null
    echo "완료. 휴지통 글 수: $(wpc post list --post_type=post --post_status=trash --format=count)"
    ;;
  restore)
    f="${1:?배치 파일 필요}"; guard
    xargs -n 200 wp --path="$WP" --skip-plugins --skip-themes post update --post_status=publish < "$f" > /dev/null
    echo "복구 완료: $(wc -l < "$f")건"
    ;;
  purge)
    f="${1:?배치 파일 필요}"; guard
    read -r -p "되돌릴 수 없습니다. 백업 확인과 승인을 받았으면 PURGE 입력: " ok
    [[ "$ok" == "PURGE" ]] || { echo "취소"; exit 1; }
    # 각 글의 첨부 파일(이미지) 먼저 완전 삭제 후 글 완전 삭제
    while read -r id; do
      wpc post list --post_type=attachment --post_parent="$id" --field=ID --format=ids
    done < "$f" | tr ' ' '\n' | grep -v '^$' > "attachments_of_$(basename "$f")"
    [[ -s "attachments_of_$(basename "$f")" ]] && xargs -n 200 wp --path="$WP" --skip-plugins --skip-themes post delete --force < "attachments_of_$(basename "$f")" > /dev/null
    xargs -n 200 wp --path="$WP" --skip-plugins --skip-themes post delete --force < "$f" > /dev/null
    echo "완전 삭제: 글 $(wc -l < "$f")건, 첨부 $(wc -l < "attachments_of_$(basename "$f")" 2>/dev/null || echo 0)건"
    ;;
  *) echo "알 수 없는 명령: $cmd" >&2; exit 1;;
esac
