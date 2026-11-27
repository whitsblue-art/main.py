#!/usr/bin/env bash
# whitsblue.co.kr 글 정리 스크립트 (v2, 2026-11-27 검토·수정본)
# - Cloudways 서버의 whitsblue.co.kr 애플리케이션 폴더에서만 동작한다.
# - 매 명령 전에 siteurl/home과 DB 이름을 다시 확인하고, 다르면 즉시 중단한다.
# - 기본 동작은 휴지통 이동(복구 가능). 완전 삭제는 purge로만, PURGE 입력 후 실행.
# - 작업 폴더(ID 목록 파일이 생기는 곳)는 public_html 밖에서 실행할 것. 예: ~/wb_cleanup
#
# 사용법:
#   ./whitsblue_cleanup.sh check   <WP경로>
#   ./whitsblue_cleanup.sh plan    <WP경로> keep_ids.txt
#   ./whitsblue_cleanup.sh trash   <WP경로> keep_ids.txt 5000
#   ./whitsblue_cleanup.sh restore <WP경로> trashed_batch_N.txt
#   ./whitsblue_cleanup.sh purge   <WP경로> trashed_batch_N.txt
#
# 환경변수: CHUNK(한 번에 처리할 ID 수, 기본 200), PAUSE(청크 사이 쉬는 초, 기본 1)
#
# v1 대비 수정:
#  1) 첫 trash가 아무것도 안 하고 종료되던 버그(ls|wc + pipefail) 수정
#  2) head 조기 종료로 인한 SIGPIPE 중단 가능성 제거
#  3) restore: post update 대신 wp_untrash_post 사용 → 글 주소(__trashed 접미사)와 원래 상태 복원
#  4) trash/purge: 용어(카테고리/태그) 개수 재계산을 배치 끝에 한 번만 → CPU 부하 감소
#  5) purge: 첨부 목록을 글마다 wp-cli 호출(수십만 번) 대신 DB 조회 한 번으로,
#     남는 글의 대표 이미지로 쓰이는 첨부는 삭제에서 제외
#  6) 청크 사이 휴식(PAUSE)으로 moon 사이트 부하 완화
#
# 비밀번호·키는 출력하지 않는다. wp-cli가 wp-config.php에서 DB 접속 정보를 직접 읽는다.
set -euo pipefail

EXPECTED_URL="https://whitsblue.co.kr"
FORBIDDEN_HOST="moon.whitsblue.co.kr"
CHUNK="${CHUNK:-200}"
PAUSE="${PAUSE:-1}"

cmd="${1:?명령 필요}"; WP="${2:?WordPress 경로 필요}"; shift 2
wpc() { wp --path="$WP" --skip-plugins --skip-themes "$@"; }

guard() {
  local url home db
  url="$(wpc option get siteurl)"
  home="$(wpc option get home)"
  db="$(wpc config get DB_NAME)"
  if [[ "$url" != "$EXPECTED_URL" || "$home" != "$EXPECTED_URL" ]]; then
    echo "중단: siteurl=$url home=$home (기대값 $EXPECTED_URL)" >&2; exit 1; fi
  if [[ "$url$home" == *"$FORBIDDEN_HOST"* ]]; then
    echo "중단: moon 사이트로 보임" >&2; exit 1; fi
  case "$PWD" in *public_html*) echo "중단: 작업 폴더가 public_html 안입니다. 밖에서 실행하세요." >&2; exit 1;; esac
  echo "대상 확인: siteurl=$url  DB=$db  path=$WP  작업폴더=$PWD"
}

# ID 파일을 CHUNK개씩 나눠 PHP 코드를 실행 ($args = ID 목록)
run_chunks() {
  local file="$1" php="$2" total done=0
  total=$(wc -l < "$file")
  while IFS= read -r line; do
    # shellcheck disable=SC2086
    wpc eval "$php" $line < /dev/null
    done=$(( done + $(wc -w <<< "$line") ))
    printf '\r  진행: %d / %d' "$done" "$total"
    sleep "$PAUSE"
  done < <(paste -d' ' $(printf -- '- %.0s' $(seq 1 "$CHUNK")) < "$file")
  echo
}

count_trash() { wpc post list --post_type=post --post_status=trash --format=count; }

case "$cmd" in
  check)
    guard
    echo "글(publish) 수: $(wpc post list --post_type=post --post_status=publish --format=count)"
    echo "글(전체 상태) 수: $(wpc post list --post_type=post --post_status=any --format=count)"
    echo "고정 페이지 수: $(wpc post list --post_type=page --post_status=any --format=count)"
    echo "휴지통 글 수:   $(count_trash)"
    echo "첨부 수:        $(wpc post list --post_type=attachment --post_status=inherit --format=count)"
    echo "EMPTY_TRASH_DAYS: $(wpc config get EMPTY_TRASH_DAYS 2>/dev/null || echo '미설정(기본 30일 후 자동 완전삭제)')"
    ;;
  plan)
    keep="${1:?keep_ids.txt 필요}"; guard
    wpc post list --post_type=post --post_status=publish --field=ID --orderby=ID --order=ASC > all_post_ids.txt
    sort -u "$keep" > .keep.sorted
    sort -u all_post_ids.txt | comm -23 - .keep.sorted > delete_candidates.txt
    found=$(sort -u all_post_ids.txt | comm -12 - .keep.sorted | wc -l)
    echo "전체 공개 글: $(wc -l < all_post_ids.txt)  남길 목록: $(wc -l < .keep.sorted) (그중 실제 존재: $found)  삭제 후보: $(wc -l < delete_candidates.txt)"
    ;;
  trash)
    keep="${1:?keep_ids.txt 필요}"; size="${2:-5000}"; guard
    [[ -s delete_candidates.txt ]] || { echo "먼저 plan 실행" >&2; exit 1; }
    shopt -s nullglob; batches=(trashed_batch_*.txt); shopt -u nullglob
    n=$(( ${#batches[@]} + 1 ))
    cat /dev/null "${batches[@]}" | sort -u > .done.sorted
    sort -u "$keep" > .keep.sorted
    sort -u delete_candidates.txt | comm -23 - .done.sorted | comm -23 - .keep.sorted \
      | awk -v m="$size" 'NR<=m' > "trashed_batch_$n.txt"
    [[ -s "trashed_batch_$n.txt" ]] || { echo "남은 후보 없음"; rm -f "trashed_batch_$n.txt"; exit 0; }
    echo "배치 $n: $(wc -l < "trashed_batch_$n.txt")건 휴지통 이동 시작 $(date '+%F %T')"
    start=$SECONDS
    run_chunks "trashed_batch_$n.txt" '
      wp_defer_term_counting(true);
      foreach ($args as $id) { $p = get_post((int)$id); if ($p && $p->post_type === "post" && $p->post_status === "publish") wp_trash_post($p->ID); }
      wp_defer_term_counting(false);'
    echo "완료 ($(( SECONDS - start ))초). 휴지통 글 수: $(count_trash)"
    ;;
  restore)
    f="${1:?배치 파일 필요}"; guard
    run_chunks "$f" '
      add_filter("wp_untrash_post_status", "wp_untrash_post_set_previous_status", 10, 3);
      wp_defer_term_counting(true);
      foreach ($args as $id) { $p = get_post((int)$id); if ($p && $p->post_status === "trash") wp_untrash_post($p->ID); }
      wp_defer_term_counting(false);'
    echo "복구 완료: $(wc -l < "$f")건 처리. 휴지통 글 수: $(count_trash)"
    ;;
  purge)
    f="${1:?배치 파일 필요}"; guard
    read -r -p "되돌릴 수 없습니다. 백업 확인과 승인을 받았으면 PURGE 입력: " ok
    [[ "$ok" == "PURGE" ]] || { echo "취소"; exit 1; }
    att="attachments_of_$(basename "$f")"
    # 배치 글에 붙은 첨부 중, 배치 밖의 글이 대표 이미지(_thumbnail_id)로 쓰는 것은 제외
    # shellcheck disable=SC2046
    wpc eval '
      global $wpdb; $ids = array_map("intval", $args); $out = [];
      foreach (array_chunk($ids, 1000) as $c) {
        $in = implode(",", $c);
        $rows = $wpdb->get_col("SELECT a.ID FROM {$wpdb->posts} a WHERE a.post_type=\"attachment\" AND a.post_parent IN ($in)
          AND a.ID NOT IN (SELECT CAST(m.meta_value AS UNSIGNED) FROM {$wpdb->postmeta} m
            WHERE m.meta_key=\"_thumbnail_id\" AND m.post_id NOT IN ($in))");
        $out = array_merge($out, $rows);
      }
      echo implode("\n", $out), $out ? "\n" : "";' $(cat "$f") > "$att"
    echo "첨부 $(wc -l < "$att")건, 글 $(wc -l < "$f")건 완전 삭제 시작 $(date '+%F %T')"
    [[ -s "$att" ]] && run_chunks "$att" '
      foreach ($args as $id) { $p = get_post((int)$id); if ($p && $p->post_type === "attachment") wp_delete_attachment($p->ID, true); }'
    run_chunks "$f" '
      wp_defer_term_counting(true);
      foreach ($args as $id) { $p = get_post((int)$id); if ($p && $p->post_type === "post" && $p->post_status === "trash") wp_delete_post($p->ID, true); }
      wp_defer_term_counting(false);'
    echo "완전 삭제 완료. 휴지통 글 수: $(count_trash)"
    ;;
  *) echo "알 수 없는 명령: $cmd" >&2; exit 1;;
esac
